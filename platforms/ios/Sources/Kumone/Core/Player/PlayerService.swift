import AVFoundation
import Foundation
import Observation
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

/// One row of the effective queue: the position in the effective
/// order plus the track occurrence at that position. Positions are
/// occurrence-accurate, so duplicate songs in one queue stay
/// distinct rows (unlike playbackKey identity).
struct QueueEntry: Identifiable {
    let position: Int
    let track: Track

    var id: Int { position }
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
struct PlayContext: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String
    /// 平台与平台内 ID（#137 C10）：LX（QQ 等）歌单/
    /// 专辑的 id 是字符串且与网易云数值 id 不同域，
    /// 旧口径只能落 .recents 误归属。nil 表示网易云
    /// 旧口径（按 id 走网易云接口重载）；非空时重载
    /// 走 LXCatalogService 对应平台。album 另需
    /// artistName 供官方曲目解析兜底匹配。
    var platform: String? = nil
    var providerID: String? = nil
    var artistName: String? = nil

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    /// LX 歌单上下文（#137 C10）：与网易版同为
    /// .playlist 归属，最近播放按平台+ID 重载。
    static func lxPlaylist(platform: LXCatalogPlatform, id: String, name: String) -> PlayContext {
        .init(kind: .playlist, id: Int(id) ?? 0, name: name,
              platform: platform.rawValue, providerID: id)
    }

    /// LX 专辑上下文（#137 C10）：与网易版同为
    /// .album 归属；id 可缺失（聚合遗留条目），
    /// 重载时按专辑名+歌手名走官方曲目解析。
    static func lxAlbum(platform: LXCatalogPlatform, id: String?, name: String, artistName: String) -> PlayContext {
        .init(kind: .album, id: id.flatMap(Int.init) ?? 0, name: name,
              platform: platform.rawValue, providerID: id, artistName: artistName)
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list. LX places
    /// (#137 C10) are identified by platform + provider
    /// id: a QQ playlist and a NetEase playlist sharing
    /// a numeric id are different places.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
            && lhs.platform == rhs.platform
            && lhs.providerID == rhs.providerID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
        hasher.combine(platform)
        hasher.combine(providerID)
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
@Observable
final class PlaybackClock {
    var progress: TimeInterval = 0
    /// 播放/暂停状态镜像（灵动岛环显隐用）：由 PlayerService
    /// 在 isPlaying 变化时同步，只在状态翻转时发布，不随
    /// tick 高频更新。缓冲卡住期间 isPlaying 保持 true，
    /// 本值同为 true（环保持显示、进度停住）。
    private(set) var isPlaying = false

    func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
    }
}

// The lyric engine is MeloX's (Core/Lyrics): PlayerService owns the
// `LyricsStore`, feeds it Echo tracks, and keeps the seek-target hold and
// system-surface lyric feed; lyric views derive focus from the MeloX
// synchronizer over `PlayerStore`.

@MainActor
@Observable
final class PlayerService {
    static let shared = PlayerService()

    // MARK: - Observable state

    private(set) var queue: [Track] = []
    /// 生效顺序：`queue` 的下标排列（恒为 queue.indices 的
    /// 一个排列）。顺序播放时即原始顺序；随机开启时为
    /// 「已播历史 + 当前 + 随机待播」。队列的单一事实源，
    /// 下一首/上一首/预备下一首全部按它推导。
    private(set) var effectiveOrder: [Int] = []
    /// 「下一首播放」插入的 queue 下标（FIFO 顺序），在
    /// 生效序中紧跟当前曲之后成块；开始播放或被跳过后
    /// 退出本表（条目本身留在队列里成为普通出现位置）。
    @ObservationIgnored private var playNextIndices: [Int] = []
    /// 随机+列表循环回绕时预生成的下一轮顺序：预备下一首
    /// （peek）与真正回绕共用同一份，避免预解析的目标与
    /// 实际回绕落点不一致。队列/模式任何变动即失效。
    @ObservationIgnored private var pendingCycleOrder: [Int]?
    private(set) var currentIndex = -1
    private(set) var currentTrack: Track?
    /// 冷启动续播恢复是否已落定（同步快照 + 后台队列合并全部
    /// 完成）。迷你栏门控以此强制 accessory 在恢复落定后重挂
    /// 一次，消除首帧以无歌状态挂载后迟迟不出现的竞态（#90）。
    private(set) var launchRestoreSettled = false
    /// 冷启动同步快照已应用的曲目 key（无快照时为 nil）：
    /// 后台完整恢复合并队列时据此区分「快照先行赋值」与
    /// 「用户已抢先播放」，前者合并、后者让路。
    @ObservationIgnored private var launchSnapshotKey: String?
    /// 最近一次写入单曲快照的 key：位置落盘每秒跑，只在
    /// 曲目变化时重写快照文件。
    @ObservationIgnored private var lastSnapshotKey: String?
    /// Signature of the last full-state snapshot actually
    /// written. The periodic foreground save re-encodes up to
    /// 1000 tracks every few seconds; when the queue, order,
    /// recents and a 30-second progress bucket are unchanged,
    /// the encode+write is skipped (the per-second position
    /// file already carries the exact resume point).
    @ObservationIgnored private var lastPersistedStateSignature: Int?
    private(set) var source: PlaySource = .none
    private(set) var isPlaying = false {
        didSet {
            guard oldValue != isPlaying else { return }
            // 同步给高频时钟的窄口径镜像（灵动岛环只观察
            // clock 判显隐，不订阅本服务的高频发布）。
            clock.setPlaying(isPlaying)
            updateListeningTime()
            if isPlaying, backendHasItem, let track = currentTrack {
                beginListeningStart(track: track)
            }
#if os(iOS)
            if !isPlaying, UIApplication.shared.applicationState == .background {
                settlePausedListeningSession()
            }
#endif
            updateSystemLyric()
        }
    }
    private(set) var isBuffering = false {
        didSet { updateSystemLyric() }
    }
    private(set) var duration: TimeInterval = 0
    /// True when the shown tier was checked against the audio file itself (not just the source's label).
    private(set) var servedQualityMeasured = false
    /// Single source of truth for the quality badge: the canonical LX
    /// type (`AudioQuality.lxType`) of the tier the current stream is
    /// actually playing at, or nil while the tier is still unresolved
    /// (badge shows 检测中). Every write goes through
    /// `publishServedQuality`, which normalizes provider vocabularies
    /// (LX types, NetEase levels, bitrate labels) to this form, so the
    /// badge, the menu hint and the log can never disagree about what
    /// is playing. The menu checkmark is the separate selection truth
    /// (`currentQuality` / `trackQualityOverride`).
    private(set) var servedQuality: String?
    /// The tier label exactly as the source returned it (before
    /// normalization), kept for the menu hint and the four-value log.
    private(set) var servedQualityProviderLabel: String?
    /// Canonical tier measured from the audio itself (track probe or
    /// file header); nil when nothing could be measured yet.
    private(set) var servedQualityMeasuredTier: String?
    /// User selection in force when the current stream was resolved
    /// (per-track override or the effective tier, including 总是最高
    /// resolving to `.master`).
    private(set) var qualitySelectionTier: AudioQuality?
    /// Tier the current resolve actually requested. Downgrade判定
    /// compares the served tier against this snapshot, never against a
    /// live selection that may have changed since the resolve started.
    /// Processing no longer caps the request (the engine chain decodes
    /// any tier); the only cap left is the per-track compat fallback
    /// after an engine-chain failure.
    private(set) var requestedQualityTier: AudioQuality?
    /// True when the engine chain failed for this track and the compat
    /// fallback (AVPlayer + processing tap) capped the request to a
    /// tappable 320k tier. The badge shows the tier really playing; the
    /// menu hint explains the fallback.
    private(set) var qualityCappedForProcessing = false
    /// The route that supplied the playable URL for the current track. This
    /// is intentionally separate from `servedQuality`: a third-party source
    /// can advertise a tier that the logged-in account does not own.
    private(set) var servedSourceLabel: String?
    /// The resolved quality belongs to one concrete track. Keeping the key
    /// next to the label prevents a late resolver from making the next song
    /// appear to have the previous song's quality.
    private(set) var servedQualityTrackKey: String?
    /// Tier pinned to the playing track by an in-player pick. The
    /// menu also writes the pick to the network preference (so later
    /// tracks follow it), but the override keeps this track's
    /// selection — and therefore the menu checkmark — stable if the
    /// settings tier or network changes mid-track. Cleared when a
    /// different track starts.
    private(set) var trackQualityOverride: AudioQuality?
    private(set) var unblockSource: String?
    private(set) var isTrial = false
    let clock = PlaybackClock()
    /// MeloX lyric engine state (Core/Lyrics). PlayerService owns the store
    /// and feeds it Echo tracks; lyric views observe the store directly.
    let lyricsStore = LyricsStore(service: LyricsService(
        settings: AppSettings.shared,
        neteaseLyrics: EchoLyricsSupplyAdapter.neteaseLyrics))
    /// Bridge consumed by the MeloX lyric views
    /// (`@Environment(PlayerStore.self)`).
    @ObservationIgnored lazy var meloPlayerStore = PlayerStore(service: self)
    /// Bumped whenever the lyric time basis jumps (seek, scrub end, track
    /// change, rate change) so MeloX's synchronizer re-anchors immediately.
    private(set) var lyricSeekRevision = 0
    /// Current lyric line identity from the MeloX timeline; drives the mini
    /// player second line and the system surfaces.
    private(set) var highlightedLyricID: LyricLine.ID?
    /// NetEase id resolved for lyric lookup (own id for NetEase tracks, a
    /// metadata match otherwise). Read by PlayerStore's Song mapping.
    private(set) var resolvedNeteaseLyricID: Int?
    #if os(iOS)
    let lyricsLiveActivityController = LyricsLiveActivityController()
    let lyricsNotificationController = LyricsNotificationController()
    /// MeloX floating-lyrics (PiP) controller; the app root hosts its
    /// picture-in-picture source and the player exposes the toggle.
    @ObservationIgnored lazy var floatingLyricsController = FloatingLyricsController(
        player: meloPlayerStore, settings: AppSettings.shared, lyricsStore: lyricsStore)
    #endif
    @ObservationIgnored private var lyricArtworkData: Data?
    @ObservationIgnored private var lyricArtworkKey: String?
    @ObservationIgnored private var lastSystemLyricPlaying = false
    /// Last lyric text actually handed to the system
    /// surfaces. The pre-first-line fallback (first line's
    /// text with a nil highlight) changes the text without
    /// changing the ID, so publishing keys off the text too.
    @ObservationIgnored private var lastSystemLyricText: String?
    @ObservationIgnored private var lastLiveActivityPushAt = Date.distantPast
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    private(set) var shuffleEnabled = false {
        didSet { UserDefaults.standard.set(shuffleEnabled, forKey: "player.shuffle") }
    }

    /// Apple Music AutoPlay: when the effective order runs out
    /// with repeat off, similar songs are appended and playback
    /// continues. Persisted like shuffle/repeat.
    var autoPlayEnabled = false {
        didSet {
            UserDefaults.standard.set(autoPlayEnabled, forKey: "player.autoPlay")
            if autoPlayEnabled {
                prefetchAutoPlayIfNeeded()
            } else {
                autoPlayFetchTask?.cancel()
                autoPlayFetchTask = nil
            }
        }
    }

    /// AutoMix master switch (Coda borrow #9): the queue
    /// capsule and 设置 → AutoMix share
    /// `AutoMixSettingsStore.enabled`; this setter is the
    /// single write path so switching off also settles any
    /// in-flight transition. The old crossfade state and
    /// its 1–12 s duration setting are deleted.
    func setAutoMixEnabled(_ enabled: Bool) {
        AutoMixSettingsStore.shared.enabled = enabled
        if !enabled { cancelTransition() }
        // Resident gain follows the switch: off returns
        // the deck home to unity, on re-applies the
        // current track's resident level when known.
        updatePrimaryHomeGain(analysis: transitionOutgoingAnalysis)
#if os(iOS)
        if enabled, transitionOutgoingAnalysis == nil, let track = currentTrack {
            applyCachedResidentGain(track: track)
        }
#endif
        // AutoMix needs the dual-deck engine chain; switching
        // it on mid-track moves the current song onto that
        // chain at the live position, switching it off moves
        // back when no processing keeps the engine chain.
#if os(iOS)
        reconcileProcessingBackend()
#endif
    }

    var autoMixEnabled: Bool {
        AutoMixSettingsStore.shared.enabled
    }

    // MARK: - Output route perception

    /// The current output port's name ("扬声器", an
    /// AirPlay receiver, Bluetooth headphones…), from
    /// `AVAudioSession.currentRoute`.
    var currentOutputRouteName: String {
#if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "未知输出"
#else
        "未知输出"
#endif
    }

    var isAirPlayRoute: Bool {
#if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { $0.portType == .airPlay }
#else
        false
#endif
    }

    var isBluetoothRoute: Bool {
#if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP
                || $0.portType == .bluetoothLE
        }
#else
        false
#endif
    }

    /// Hardware output latency (render → ear), seconds.
    /// Perception layer only: seam scheduling never
    /// reads this (an estimated compensation would
    /// pollute local playback when the estimate is
    /// wrong — Coda's AirPlay v1 rule).
    var outputLatencySeconds: TimeInterval {
#if os(iOS)
        AVAudioSession.sharedInstance().outputLatency
#else
        0
#endif
    }

    /// The media position the listener is hearing right
    /// now: the render position minus the output
    /// latency. For countdowns and "how long until I
    /// hear the seam" perception; playback state and
    /// seam triggers keep using the render clock.
    var audiblePlaybackTime: TimeInterval {
        max(livePlaybackTime - outputLatencySeconds, 0)
    }

    /// Seconds until the listener hears the current
    /// track end (perception-layer countdown).
    var audibleRemainingSeconds: TimeInterval {
        max(duration - audiblePlaybackTime, 0)
    }

    /// Whether AutoPlay can fetch similar songs for the current
    /// queue's tail. Local/unknown-source tracks have no similar
    /// source, so the queue button disables (official behaviour
    /// for imported music).
    var autoPlayAvailable: Bool {
        guard !isFMMode, let seed = autoPlaySeedTrack else { return false }
        return Self.autoPlayPlatform(for: seed) != nil
    }

    private var autoPlaySeedTrack: Track? {
        if let lastPosition = effectiveOrder.indices.last,
           effectiveOrder.indices.contains(lastPosition) {
            return queue[effectiveOrder[lastPosition]]
        }
        return currentTrack
    }

    private static func autoPlayPlatform(for track: Track) -> LXCatalogPlatform? {
        let source = (track.source ?? track.sourceMetadata["source"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch source {
        case "", "wy", "163", "netease", "neteasecloudmusic", "cloudmusic":
            return .wy
        case "tx", "qq", "qqmusic", "qq-music":
            return .tx
        case "kg": return .kg
        case "kw": return .kw
        // Legacy am/dz/ytm seeds (build132): no catalogue
        // remains to continue from, so auto-play reports
        // unavailable instead of inventing a route.
        default:
            return nil
        }
    }

    func toggleAutoPlay() {
        guard !isFMMode, autoPlayAvailable else { return }
        autoPlayEnabled.toggle()
    }

    func toggleAutoMix() {
        setAutoMixEnabled(!autoMixEnabled)
    }

    var volume: Float = 1 {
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
    var playbackRate: Float = 1 {
        didSet {
            let clamped = min(max(playbackRate, 0.5), 2.0)
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            UserDefaults.standard.set(Double(playbackRate), forKey: "player.playbackRate")
            guard isPlaying else { return }
            backendSetRate(playbackRate)
            lyricSeekRevision &+= 1
            updateSystemLyric()
            // The sampler's sleep was scaled by the old rate.
            restartLyricSampling()
            NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
        }
    }

    private(set) var isFMMode = false
    private(set) var fmUpcoming: [Track] = []
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    private(set) var recentContexts: [PlayContext] = []
    /// Songs actually started on this device, newest first. Separate from the
    /// NetEase play-count ranking and from `recentContexts`, which stores places.
    private(set) var recentTracks: [Track] = []
    /// The lyric line under the MeloX timeline focus, for the mini player
    /// and other compact surfaces. Nil before the first line or without
    /// lyrics.
    var currentLyricLine: LyricLine? {
        guard let highlightedLyricID else { return nil }
        return lyricsStore.lyrics.first { $0.id == highlightedLyricID }
    }
    /// The time basis MeloX lyric views render against: the scrub preview
    /// while dragging, the seek target while AVPlayer catches up, and the
    /// engine position otherwise.
    var karaokeTime: TimeInterval {
        if isScrubbing { return progress }
        if let lyricSeekTarget { return lyricSeekTarget.target }
        return livePlaybackTime
    }
    var activePanel: RightPanel?
    var showNowPlaying = false
    /// 用户主动点播计数：play(tracks:)/playTrack/playQueueIndex
    /// 等用户入口每次真正开始播放时递增；自动切歌
    /// （advanceToNext/startPlaying）不递增。主窗口据此
    /// 判定本次播放的来源 tab（搜索内点播武装迷你栏并
    /// 展开播放页，自动切歌不重复展开）。
    private(set) var userPlayBeganToken = 0
    /// Set by the player screen (tap on the artist); the main window pushes it onto the current tab.
    var pendingDestination: Destination?

    /// Resolves the artist-page destination for one of a track's artists
    /// by the track's source platform. Returns nil when the artist cannot
    /// be opened (blank name, or a platform with no artist page); the
    /// unsupported-platform case keeps its toast, the blank-name case is
    /// a silent no-op so a tap on a non-navigable name does nothing.
    func artistDestination(for artist: ArtistRef, track: Track) -> Destination? {
        guard !artist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let source = (track.source ?? track.sourceMetadata["source"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch source {
        case "", "wy", "163", "netease", "neteasecloudmusic", "cloudmusic":
            return artist.id > 0
                ? .artist(artist.id, seedName: artist.name, seedAvatarURL: artist.picUrl?.resizedImageURL(512))
                : .lxArtist(source: .wy, name: artist.name, avatarURL: artist.picUrl,
                            artistID: artist.providerID)
        default:
            let key = ["qq", "qqmusic", "qq-music"].contains(source) ? "tx" : source
            guard let platform = LXCatalogPlatform(rawValue: key) else {
                FeedbackCenter.shared.show("暂不支持打开该平台的歌手页", kind: .failure)
                return nil
            }
            // Tracks carry the platform-native singer id (QQ mid)
            // on the artist ref;
            // pass it through so follow/brief on the artist page
            // never has to guess the singer from the name alone.
            // The page still resolves by official search when a
            // track arrived without one.
            let providerID = artist.providerID ?? (artist.id > 0 ? String(artist.id) : nil)
            return .lxArtist(source: platform, name: artist.name, avatarURL: artist.picUrl,
                             artistID: providerID)
        }
    }

    /// Opens the artist page of one of the current track's artists and closes the player.
    /// Used where the player has no presentation of its own to host the
    /// artist page (iPad embedded player, macOS): the main window pushes
    /// the destination onto the current tab. The iPhone full-screen
    /// player instead presents the artist page over itself (see
    /// NowPlayingView) so the player stays up underneath.
    func openArtist(_ artist: ArtistRef, for track: Track) {
        guard let destination = artistDestination(for: artist, track: track) else { return }
        pendingDestination = destination
        showNowPlaying = false
    }

    /// Opens a destination from a surface without its own
    /// navigation stack (queue panel overlay): closes the
    /// panel and player, the main window pushes the
    /// destination onto the current tab.
    func openDestination(_ destination: Destination) {
        activePanel = nil
        pendingDestination = destination
        showNowPlaying = false
    }

    /// The list the player is walking through, in effective order.
    var activeQueue: [Track] {
        effectiveOrder.compactMap { queue.indices.contains($0) ? queue[$0] : nil }
    }

    /// Upcoming rows of the current cycle (effective positions
    /// after the current one), occurrence-accurate. The queue UI
    /// iterates these so duplicate songs keep distinct identities
    /// and row actions land on the exact occurrence tapped.
    var upcomingEntries: [QueueEntry] {
        guard currentIndex >= 0, currentIndex + 1 < effectiveOrder.count else {
            return []
        }
        // 不设上限（#125：原 prefix(200) 使队列显示截断，
        // 用户要求不限量；列表渲染走 List/LazyVStack 懒加载）。
        return ((currentIndex + 1)..<effectiveOrder.count).map { position in
            QueueEntry(position: position, track: queue[effectiveOrder[position]])
        }
    }

    /// 完整队列（生效序全部位置，含当前曲之前的已播段）：
    /// 队列 UI 用它渲染，打开时定位当前行、可向上翻看
    /// 已播歌曲、向下滚到队尾。不设数量上限。
    var queueEntries: [QueueEntry] {
        effectiveOrder.indices.compactMap { position -> QueueEntry? in
            let queueIndex = effectiveOrder[position]
            guard queue.indices.contains(queueIndex) else { return nil }
            return QueueEntry(position: position, track: queue[queueIndex])
        }
    }

    /// 队列 UI 全量列表的拖动重排：只允许在当前曲之后的
    /// 待播段内移动（已播段与当前行不可拖），偏移为全量
    /// 列表下标，内部换算回待播段后走 moveUpcoming。
    func moveQueueEntries(fromOffsets: IndexSet, toOffset: Int) {
        guard currentIndex >= 0 else { return }
        guard fromOffsets.allSatisfy({ $0 > currentIndex }),
              toOffset > currentIndex else { return }
        let segmentOffsets = IndexSet(fromOffsets.map { $0 - (currentIndex + 1) })
        moveUpcoming(fromOffsets: segmentOffsets, toOffset: toOffset - (currentIndex + 1))
    }

    var upcomingTracks: [Track] {
        upcomingEntries.map(\.track)
    }

    func playQueueIndex(_ index: Int) {
        guard effectiveOrder.indices.contains(index) else { return }
        if index == currentIndex {
            if !isPlaying { togglePlayPause() }
            return
        }
        userPlayBeganToken += 1
        jumpToEffectivePosition(index)
    }

    /// Track-based jump kept for CarPlay's Up Next list, which
    /// hands back a track rather than a position: lands on the
    /// first upcoming occurrence of that track.
    func jumpTo(_ track: Track) {
        let key = track.playbackKey
        if let entry = upcomingEntries.first(where: { $0.track.playbackKey == key }) {
            jumpToQueuePosition(entry.position)
            return
        }
        if let position = effectiveOrder.firstIndex(where: {
            queue[$0].playbackKey == key
        }) {
            jumpToQueuePosition(position)
        }
    }

    /// Queue-row tap: jump within the effective order without the
    /// user-play token (the player is already open; arming logic
    /// for fresh taps does not apply).
    func jumpToQueuePosition(_ position: Int) {
        guard effectiveOrder.indices.contains(position), position != currentIndex else {
            return
        }
        jumpToEffectivePosition(position)
    }

    /// Starts the effective position, keeping the play-next block
    /// semantics: tapping a queued play-next entry starts it in
    /// place — the block entries queued before it stay in the
    /// queue as the played segment right before the new current
    /// row, so Previous and tapping them still reach them
    /// (F4-14, user decision 2026-12-18); tapping any other row
    /// moves the pending play-next block to right after the
    /// tapped row.
    private func jumpToEffectivePosition(_ position: Int) {
        // 块内跳播原地起播、块外跳播移块（纯函数
        // 规划，Coda 借鉴 #6）；startEffectivePosition
        // 负责修剪已被到达的块成员。
        guard let plan = PlaybackQueuePlan.jumpPlan(
            order: effectiveOrder, block: playNextIndices,
            position: position) else { return }
        effectiveOrder = plan.order
        startEffectivePosition(plan.targetPosition, autoAdvance: false)
    }

    /// Starts playback at an effective position. Play-next entries
    /// at or before the new position (including the one starting)
    /// leave the pending block: they have been reached or passed.
    private func startEffectivePosition(_ position: Int, autoAdvance: Bool,
                                        startOffset: TimeInterval = 0) {
        guard effectiveOrder.indices.contains(position) else { return }
        currentIndex = position
        if !playNextIndices.isEmpty {
            playNextIndices = PlaybackQueuePlan.prunedBlock(
                order: effectiveOrder, block: playNextIndices,
                startedPosition: position)
        }
        startPlaying(queue[effectiveOrder[position]],
                     resumeAt: startOffset > 0 ? startOffset : nil,
                     autoAdvance: autoAdvance,
                     transitionEntry: startOffset > 0)
    }

    /// Removes queue entries by queue index and remaps every
    /// index-based structure. Callers only remove entries after
    /// the current position, so `currentIndex` stays valid.
    private func removeQueueEntries(_ queueIndices: [Int]) {
        guard !queueIndices.isEmpty else { return }
        let removed = Set(queueIndices)
        queue = queue.enumerated()
            .filter { !removed.contains($0.offset) }
            .map(\.element)
        let planned = PlaybackQueuePlan.removingEntries(
            order: effectiveOrder, block: playNextIndices, removed: removed)
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    /// 最近播放的歌手名（按最近出现顺序去重）：关注歌手
    /// 排序用（#139 批 4 自 PlaybackRecentSnapshot 迁入，
    /// 派生逻辑逐字保留；读 recentTracks 注册追踪）。
    var recentArtistNames: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for track in recentTracks {
            for artist in track.artists where seen.insert(artist.name).inserted {
                names.append(artist.name)
            }
        }
        return names
    }

    /// Whether the system can restore something meaningful after the app has
    /// been terminated or the AVPlayer item has been released.
    var hasResumablePlayback: Bool {
        currentTrack != nil || !queue.isEmpty || !recentContexts.isEmpty
    }

    @ObservationIgnored private var lastProgressPersistAt = Date.distantPast
    @ObservationIgnored private var lastPositionPersistAt = Date.distantPast
    func savePlaybackProgress() {
        persistState()
        // The lightweight position file is written synchronously so a
        // background kill cannot lose it to a still-encoding snapshot.
        persistPosition(progress)
        lastProgressPersistAt = Date()
    }

    var currentQuality: AudioQuality {
        // Per-network tiers + 总是最高 resolve in SettingsManager.
        // Processing does not override this: the engine chain decodes
        // the selected tier as-is (only a per-track engine failure
        // falls back to a capped compat resolve).
        trackQualityOverride ?? SettingsManager.shared.effectiveAudioQuality
    }

    /// The tier the current stream is actually playing at, normalized
    /// through `AudioQuality(lxType:)`. Nil while unresolved or when
    /// the stored result belongs to another track (a late resolver
    /// must never label the next song with the previous tier).
    var currentServedQuality: AudioQuality? {
        guard servedQualityTrackKey == currentTrack?.playbackKey,
              let servedQuality else { return nil }
        return AudioQuality(lxType: servedQuality)
    }

    /// Badge text for the player quality capsule. Both player
    /// surfaces read this one value so they can never diverge:
    /// the served tier's display name, or 检测中 before the resolve
    /// (and its measurement) settles.
    var servedQualityBadgeText: String {
        // Preview streams (build131 aggregate fallback) are
        // labelled 试听, never a measured tier: the 30-second
        // identity outranks whatever bitrate the file has.
        if servedQualityTrackKey == currentTrack?.playbackKey,
           servedQuality == "preview" {
            return "试听"
        }
        return currentServedQuality?.sourceDisplayName ?? "检测中"
    }

    /// Persistent explanation shown in the quality menu when the
    /// playing tier differs from the selection, so a transient toast
    /// is not the only place the mismatch is explained. Anchored to
    /// the resolve-time snapshots: the compat-fallback cap after an
    /// engine-chain failure, then a source downgrade against the
    /// requested tier, then selection drift (settings or network
    /// changed after this stream resolved). Processing itself never
    /// lowers the tier anymore — the engine chain decodes any tier.
    var qualityPlaybackNotice: String? {
        guard currentTrack != nil else { return nil }
        if servedQualityTrackKey == currentTrack?.playbackKey,
           servedQuality == "preview" {
            return "当前为 30 秒试听片段，未找到可播放的完整音源"
        }
        guard let served = currentServedQuality else {
            // Still resolving this track: say so instead of leaving
            // the checkmark next to a 检测中 badge unexplained. A
            // failed resolve stops playback, so no hint then.
            return isPlaying ? "正在按所选音质解析当前歌曲…" : nil
        }
        let servedRank = Self.qualityTierRank(served)
        let selection = qualitySelectionTier ?? currentQuality
        if qualityCappedForProcessing,
           servedRank > Self.qualityTierRank(selection) {
            return "引擎链失败，已回退兼容模式：本曲当前按 \(served.sourceDisplayName) 播放以保证处理生效，所选「\(selection.displayName)」将在下一首恢复"
        }
        if let requested = requestedQualityTier,
           servedRank > Self.qualityTierRank(requested) {
            return "这首歌没有「\(requested.displayName)」音源，当前按 \(served.sourceDisplayName) 播放"
        }
        let liveSelection = currentQuality
        if servedRank > Self.qualityTierRank(liveSelection) {
            let requestedName = requestedQualityTier?.displayName ?? served.displayName
            return "当前歌曲以「\(requestedName)」播放；所选「\(liveSelection.displayName)」将在下一首生效"
        }
        return nil
    }

    /// Position in the highest-to-lowest quality order (smaller =
    /// better), compared by LX type so the legacy 320k alias
    /// (.higher) ranks with .exhigh. Platform-independent twin of
    /// the iOS-only `qualityRank(_:)` used by the resolvers.
    nonisolated static func qualityTierRank(_ tier: AudioQuality) -> Int {
        AudioQuality.allCases.firstIndex { $0.lxType == tier.lxType } ?? .max
    }

    /// Canonical LX type for any provider vocabulary: LX types,
    /// NetEase level names, and numeric bitrate labels. Returns nil
    /// for "unknown" and anything unmappable, so an unverifiable
    /// label shows 检测中 instead of leaking raw text ("EXHIGH",
    /// "未知（音源未返回音质字段）") into the badge. Numeric labels
    /// bucket at the same 224 kbps threshold the stream measurement
    /// uses; the raw label survives in `servedQualityProviderLabel`
    /// and the log.
    nonisolated static func canonicalQualityType(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if raw.lowercased() == "preview" { return "preview" }
        if let quality = AudioQuality(lxType: raw) { return quality.lxType }
        if let quality = AudioQuality(neteaseLevel: raw) { return quality.lxType }
        let numeric = raw.lowercased()
            .replacingOccurrences(of: "kbps", with: "")
            .replacingOccurrences(of: "k", with: "")
        if let kbps = Int(numeric), kbps > 0 {
            return kbps >= 224 ? "320k" : "128k"
        }
        return nil
    }

    /// The one write path for the badge truth. Normalizes the
    /// display tier, records the provider label and measured tier
    /// beside it, and logs the four-value对照 (请求档 / 解析档 /
    /// 实测档 / 显示档 + 判定依据) whenever the badge value changes.
    private func publishServedQuality(displayRaw: String?,
                                      providerLabel: String?,
                                      measuredTier: String?,
                                      basis: String,
                                      for track: Track) {
        // A preview stream keeps its 试听 identity: the
        // measured bitrate of a 30-second clip must never
        // relabel it as a full-song tier.
        let isPreview = displayRaw?.lowercased() == "preview"
            || providerLabel?.lowercased() == "preview"
        let display = isPreview ? "preview" : Self.canonicalQualityType(displayRaw)
        let measured = Self.canonicalQualityType(measuredTier)
        let previousDisplay = servedQualityTrackKey == track.playbackKey ? servedQuality : nil
        servedQualityProviderLabel = providerLabel
        servedQualityMeasuredTier = measured
        servedQualityMeasured = measured != nil
        servedQuality = display
        servedQualityTrackKey = track.playbackKey
        NowPlayingManager.shared.updateResolvedQuality(display, for: track)
        if display != previousDisplay {
            logServedQualityBadge(track: track, providerLabel: providerLabel,
                                  measuredTier: measured, display: display, basis: basis)
        }
    }

    /// Clears the badge truth for a new resolve (track change or
    /// re-resolve after a pick), logging the visible reset to 检测中
    /// so a stale tier can be traced if one ever survives.
    private func clearServedQuality(for track: Track) {
        let previousDisplay = servedQuality
        servedQuality = nil
        servedQualityProviderLabel = nil
        servedQualityMeasuredTier = nil
        servedQualityMeasured = false
        servedSourceLabel = nil
        servedQualityTrackKey = nil
        if previousDisplay != nil {
            logServedQualityBadge(track: track, providerLabel: nil,
                                  measuredTier: nil, display: nil,
                                  basis: "新解析开始，旧徽标已清除")
        }
    }

    /// Four-value对照 log for every badge update: what was selected,
    /// what the resolve requested (after the processing cap), what
    /// the source returned, what the file measured, and what the
    /// badge now shows, with the判定依据.
    private func logServedQualityBadge(track: Track,
                                       providerLabel: String?,
                                       measuredTier: String?,
                                       display: String?,
                                       basis: String) {
        let selection = qualitySelectionTier ?? currentQuality
        let requested = requestedQualityTier ?? selection
        let capNote = qualityCappedForProcessing
            ? "（兼容模式封顶：所选「\(selection.displayName)」→ 请求「\(requested.displayName)」）"
            : ""
        let providerCanonical = Self.canonicalQualityType(providerLabel)
        let providerLine: String = {
            guard let providerLabel else { return "无" }
            if let providerCanonical, providerCanonical != providerLabel {
                return "\(providerLabel) → 规范化 \(providerCanonical)"
            }
            return providerLabel
        }()
        let displayLine = display.flatMap(AudioQuality.init(lxType:))?.sourceDisplayName ?? "检测中"
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放音质",
            message: "徽标更新：《\(track.name)》→ \(displayLine)",
            detail: [
                "歌曲：\(track.name) · \(track.artistNames)",
                "所选音质：\(selection.displayName)（\(selection.lxType)）",
                "请求档：\(requested.displayName)（\(requested.lxType)）\(capNote)",
                "解析档（音源返回）：\(providerLine)",
                "实测档：\(measuredTier ?? "未测出")",
                "显示档：\(displayLine)\(display.map { "（\($0)）" } ?? "")",
                "判定依据：\(basis)",
            ].joined(separator: "\n")
        )
    }

#if os(iOS)
    // MARK: - Playback backends (AVPlayer chain / engine chain)

    /// Which chain is producing audio for the current track. Processing
    /// (EQ / balance / vocal separation) runs on the engine chain, which
    /// decodes any tier itself; everything else stays on AVPlayer.
    private enum PlaybackBackend { case avPlayer, engine }

    @ObservationIgnored private var activeBackend: PlaybackBackend = .avPlayer
    @ObservationIgnored private var enginePlayer: EngineAudioPlayer?
    /// Tracks whose engine chain failed this session: they stay on the
    /// AVPlayer compat chain (with the old 320k cap) so a broken stream
    /// cannot loop between chains. Scoped per track, session-only.
    @ObservationIgnored private var engineFallbackTrackKeys: Set<String> = []
    /// Generation that already spent its one engine-chain
    /// retry after a fallback mark (build144: the mark
    /// parked the outgoing track on AVPlayer for the
    /// whole song, so the dual-deck overlap could never
    /// arm). One retry per generation, inside the
    /// prepare window; a second failure re-marks.
    @ObservationIgnored private var engineFallbackRetryGeneration = -1
    /// URL the current track resolved to; chain switches reuse it so a
    /// processing toggle never needs a re-resolve.
    @ObservationIgnored private var currentResolvedURL: URL?
    /// Read-only view of the current track's resolved source URL
    /// for backdrop beat analysis; nil until a track resolves.
    var currentAudioSourceURL: URL? { currentResolvedURL }
    @ObservationIgnored private var engineTickerTask: Task<Void, Never>?
    /// Stall backstop for the engine chain: the pump's buffering events
    /// cannot fire while a reader pull is blocked on the network, so the
    /// position ticker also watches for a frozen position.
    @ObservationIgnored private var engineStallPosition: TimeInterval = -1
    @ObservationIgnored private var engineStallSince: Date?
    /// True after the engine chain reported end-of-track; the ticker
    /// must not republish the end position over the queue-end reset.
    @ObservationIgnored private var enginePlaybackEnded = false
    /// True while the ticker's stall backstop (not a pump event) owns
    /// the buffering flag, so only it clears what it set.
    @ObservationIgnored private var engineStallBuffering = false

    /// The chain a track should play on right now: engine whenever
    /// processing would audibly change the samples or AutoMix is
    /// on (its overlap needs two decks on one render clock),
    /// AVPlayer otherwise (including per-track compat fallback
    /// after an engine failure).
    private func desiredBackend(for track: Track) -> PlaybackBackend {
        if engineFallbackTrackKeys.contains(track.playbackKey) { return .avPlayer }
        if MoumusicEqualizer.shared.isAudiblyProcessing { return .engine }
        if AutoMixSettingsStore.shared.enabled { return .engine }
        return .avPlayer
    }

    /// Entry point kept for the processing controls (EQ toggle, balance
    /// slider, vocal fader): processing state may have changed, so make
    /// sure the playing chain matches. Idempotent — the equalizer's
    /// flip notification calls the same reconcile, and a matching chain
    /// is a no-op (engine EQ parameters sync live via Combine).
    func restartCurrentForAudioProcessing() {
        reconcileProcessingBackend()
    }

    private func reconcileProcessingBackend() {
        // Mid-resolve there is nothing to switch yet: the load picks
        // the desired chain when it lands, and the load/probe settle
        // hooks reconcile again for flips that happened meanwhile.
        guard let track = currentTrack, let url = currentResolvedURL,
              backendHasItem else { return }
        let desired = desiredBackend(for: track)
        guard desired != activeBackend else { return }
        switchBackend(to: desired, track: track, url: url)
    }

    /// Plan-ready hook (build144): a transition plan
    /// locking in is the last reliable moment to notice
    /// the outgoing track is not on the chain the plan
    /// needs. Reconcile catches switch flips the
    /// mid-resolve guard swallowed; the fallback retry
    /// gives a track whose engine chain failed earlier
    /// this session one more engine attempt while the
    /// prepare window still has room to arm the overlap.
    private func onTransitionPlanReady() {
#if os(iOS)
        reconcileProcessingBackend()
        retryEngineChainIfNeeded()
#endif
    }

    private func retryEngineChainIfNeeded() {
#if os(iOS)
        guard AutoMixSettingsStore.shared.enabled,
              activeBackend == .avPlayer, isPlaying, backendHasItem,
              !engineTransitionScheduled, !engineTransitionAdopted,
              engineFallbackRetryGeneration != resolveGeneration,
              let track = currentTrack,
              engineFallbackTrackKeys.contains(track.playbackKey),
              let planned = transitionPlan,
              transitionPlanGeneration == resolveGeneration else { return }
        let remaining = max(duration - livePlaybackTime, 0)
        guard remaining > planTriggerRemaining(planned) + 15 else { return }
        engineFallbackRetryGeneration = resolveGeneration
        engineFallbackTrackKeys.remove(track.playbackKey)
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "引擎链重试：《\(track.name)》",
            detail: String(
                format: "本曲此前引擎链失败已回退兼容模式；AutoMix 计划已就绪且剩余 %.0f 秒，清除回退标记重试引擎链一次，再失败则本曲不再重试。",
                remaining))
        reconcileProcessingBackend()
#endif
    }

    /// Moves the current track to the other chain at the current
    /// position. The old chain stops before the new one starts, so the
    /// two never overlap; the position error is the new chain's start
    /// anchor (exact for the engine reader, seek-landed for AVPlayer).
    private func switchBackend(to backend: PlaybackBackend, track: Track, url: URL) {
        // A chain switch stops the engine player (both decks);
        // settle any deck transition first so the switch lands
        // on the audible track at unity deck gain.
        if engineTransitionActive { settleEngineTransition(cancelled: true) }
        let position = livePlaybackTime
        let wasPlaying = isPlaying
        let generation = resolveGeneration
        DiagnosticLogStore.shared.append(
            level: .info, category: "播放链",
            message: "处理开关切换播放链：《\(track.name)》→ \(backend == .engine ? "engine" : "player")",
            detail: String(format: "切换位置 %.1f 秒，%@播放", position, wasPlaying ? "继续" : "保持暂停"))
        if activeBackend == .engine {
            enginePlayer?.stop()
            engineTickerTask?.cancel()
            engineTickerTask = nil
        } else {
            detachAVPlayerItem()
        }
        // Seek state belongs to the old chain; void its callbacks the
        // same way a track change does.
        seekGeneration &+= 1
        seekInFlight = false
        queuedSeekTarget = nil
        pendingSeek = nil
        lyricSeekTarget = nil
        enginePlaybackEnded = false
        let staleSeekCompletions = queuedSeekCompletions
        queuedSeekCompletions = []
        staleSeekCompletions.forEach { $0() }
        activeBackend = backend
        progress = position
        persistPosition(position)
        lyricSeekRevision &+= 1
        switch backend {
        case .engine:
            loadEngineChain(track: track, url: url, generation: generation,
                            startAt: position, autoplay: wasPlaying)
        case .avPlayer:
            loadAVPlayerChain(track: track, url: url, generation: generation,
                              startAt: position, autoplay: wasPlaying)
        }
        updateSystemLyric()
    }

    /// Starts the engine chain for an already-resolved URL. Used by the
    /// resolve path (fresh track) and by chain switches alike.
    private func loadEngineChain(track: Track, url: URL, generation: Int,
                                 startAt: TimeInterval, autoplay: Bool,
                                 fadeIn: Bool = false) {
        activeBackend = .engine
        let player = enginePlayer ?? makeEnginePlayer()
        enginePlayer = player
        // The deck home in force already reserves the
        // headroom (or is unity at a fresh start, where
        // startPlaying zeroed the make-up); land the
        // matching make-up with the chain switch so the
        // level carries across chains.
        player.setMasterMakeupDB(
            primaryDeckHomeGain < 1 || primaryTrimGain != 1
                ? masterMakeupTargetDB : player.masterMakeupDB)
        isBuffering = true
        engineStallPosition = -1
        engineStallSince = nil
        engineStallBuffering = false
        enginePlaybackEnded = false
        // Fresh-track starts fade in like the AVPlayer path; chain
        // switches continue at full gain. A transition ramp
        // in flight owns the gain instead (review P2-10).
        if transitionOwnsGain {
            player.setGain(primaryDeckHomeGain)
        } else if fadeIn, fadeEnabled {
            player.setGain(0)
        }
        if startAt > 0 {
            isRestoringSeek = true
            beginLyricSeek(to: startAt)
        }
        startEngineTicker(generation: generation)
        observeEngineFailure(track: track, url: url, generation: generation,
                             startPosition: startAt)
        Task { [weak self] in
            await player.load(url: url, logLabel: track.name,
                              startAt: startAt, rate: self?.playbackRate ?? 1,
                              autoplay: autoplay)
            guard let self, generation == self.resolveGeneration,
                  self.activeBackend == .engine else { return }
            self.isRestoringSeek = false
            // The reader starts exactly at the anchor; re-anchor lyrics
            // on the engine's own position like the AVPlayer restore
            // path does on its seek landing.
            let landed = player.currentTime
            self.lyricSeekTarget = nil
            self.progress = landed
            self.lyricSeekRevision &+= 1
            self.beginSeekVerification(landed: landed)
            self.persistPosition(landed)
            self.updateSystemLyric()
            self.reanchorSystemSurfaces(landed: landed)
            if fadeIn, !self.transitionOwnsGain { self.fadeVolume(to: 1, duration: 0.6) }
            if let pending = self.pendingSeek {
                // A seek arrived while the chain was loading; apply it
                // now (drainSeek flushes its queued completions).
                self.pendingSeek = nil
                self.seek(to: pending)
            } else if !self.queuedSeekCompletions.isEmpty {
                let completions = self.queuedSeekCompletions
                self.queuedSeekCompletions = []
                completions.forEach { $0() }
            }
            // Processing may have flipped off while the engine loaded.
            self.reconcileProcessingBackend()
        }
    }

    /// Starts the AVPlayer chain for an already-resolved URL after a
    /// chain switch (the resolve path builds its item inline instead).
    /// Seek-then-play with the landed position as the lyric truth,
    /// mirroring the restore gate in `resolveAndLoad`.
    private func loadAVPlayerChain(track: Track, url: URL, generation: Int,
                                   startAt: TimeInterval, autoplay: Bool) {
        activeBackend = .avPlayer
        AudioSpectrum.shared.beginPreparing()
        let asset = Self.needsPreciseTiming(url)
            ? AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            : AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 0
        AudioSpectrum.shared.markUntappable()
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleItemEnded() }
        }
        fadeTask?.cancel()
        // 过渡斜坡进行中时新条目以斜坡增益入场，不许
        // 重置为全音量冲掉斜坡（#96 双声冲顶根因）。
        engine.volume = chainRestingGain
        engine.replaceCurrentItem(with: item)
        observePlaybackFailure(track: track, item: item, url: url, generation: generation)
        attachSpectrumTap(to: item, asset: asset, generation: generation)
        guard startAt > 0 else {
            if autoplay { engine.playImmediately(atRate: playbackRate) }
            return
        }
        isRestoringSeek = true
        beginLyricSeek(to: startAt)
        let gate = PlaybackStartGate()
        engine.seek(to: CMTime(seconds: startAt, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 0.1, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.1, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                guard let self, gate.take(),
                      generation == self.resolveGeneration,
                      self.activeBackend == .avPlayer,
                      self.engine.currentItem === item else { return }
                self.isRestoringSeek = false
                if autoplay { self.engine.playImmediately(atRate: self.playbackRate) }
                let landed = self.engine.currentTime().seconds
                if landed.isFinite {
                    self.lyricSeekTarget = nil
                    self.progress = landed
                    self.lyricSeekRevision &+= 1
                    self.beginSeekVerification(landed: landed)
                    self.persistPosition(landed)
                }
                self.updateSystemLyric()
                // 系统面与歌词同锚：歌词行未变化时 updateSystemLyric
                // 不发布，锚点必须在这里无条件纠正到落点。
                self.reanchorSystemSurfaces(landed: self.livePlaybackTime)
            }
        }
    }

    /// Probe-settle tap attach for a chain-switched AVPlayer item: the
    /// quality truth is already settled, only the spectrum tap (which
    /// also carries compat-mode processing) needs splicing in.
    private func attachSpectrumTap(to item: AVPlayerItem, asset: AVURLAsset, generation: Int) {
        Task { [weak self, weak item] in
            guard let self else { return }
            let probed = await self.loadAudioTrack(from: asset, timeout: 6)
            guard generation == self.resolveGeneration, let item,
                  self.engine.currentItem === item else { return }
            if let probed, await Self.spectrumTapIsSafe(for: probed),
               let mix = AudioSpectrum.shared.makeAudioMix(for: probed) {
                item.audioMix = mix
            }
        }
    }

    private func makeEnginePlayer() -> EngineAudioPlayer {
        let player = EngineAudioPlayer()
        player.primaryHomeGain = primaryDeckHomeGain
        player.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .ended:
                guard self.activeBackend == .engine, self.currentTrack != nil else { return }
                self.enginePlaybackEnded = true
                self.handleItemEnded()
            case .failed(let reason):
                self.handleEngineFailure(reason: reason)
            case .buffering(let buffering):
                guard self.activeBackend == .engine else { return }
                self.isBuffering = buffering
            case .firstAudio(_):
                guard self.activeBackend == .engine else { return }
                self.engineLoadRetryKey = nil
                self.isBuffering = false
                self.lyricSeekRevision &+= 1
                self.updateSystemLyric()
                self.handoffFirstAudioReached()
            }
        }
        player.onSecondaryEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .ended:
                // The outgoing deck finished during the overlap:
                // the ramp has nothing left to fade, settle now.
                if self.engineTransitionAdopted {
                    self.finishEngineTransition()
                }
            case .failed(let reason):
                self.handleSecondaryDeckFailure(reason: reason)
            case .buffering, .firstAudio:
                break
            }
        }
        return player
    }

    /// Engine-chain failure → compat fallback for this track only: mark
    /// it, say so in the log and a toast, and re-resolve at the current
    /// position. The re-resolve caps to a tappable tier so processing
    /// still applies through the tap.
    private func handleEngineFailure(reason: String) {
        guard activeBackend == .engine, let track = currentTrack else { return }
        // A decoder-class failure gets one fresh-URL
        // engine retry before the fallback mark: the
        // field case is a signed direct link (NetEase
        // VIP FLAC, LX) that aged out between resolve
        // and decode, which a re-resolve cures and a
        // fallback mark would punish for the whole song.
        let decoderFailure = reason.contains("解码")
            || reason.contains("无法读取音频格式")
            || reason.contains("音频轨道")
        if decoderFailure, engineLoadRetryKey != track.playbackKey {
            engineLoadRetryKey = track.playbackKey
            if let failedURL = currentResolvedURL {
                playbackRejects[track.playbackKey, default: []]
                    .insert(failedURL.absoluteString)
#if os(iOS)
                if failedURL.isFileURL {
                    Task { await MusicCacheManager.shared.removeEntry(forFileURL: failedURL) }
                }
#endif
            }
            DiagnosticLogStore.shared.append(
                level: .warning, category: "播放链",
                message: "引擎链解码失败，重新解析直链重试：《\(track.name)》",
                detail: "原因：\(reason)\n已排除失败直链并重新解析，仍走引擎链；再次失败才回退兼容模式。")
            let resumeAt = progress > 3 ? progress : nil
            startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                         preserveTrackQualityOverride: true,
                         autoAdvance: currentStartWasAutoAdvance)
            return
        }
        engineFallbackTrackKeys.insert(track.playbackKey)
        // The URL that just failed on the engine chain joins
        // the reject list: without it the compat re-resolve
        // could hand the same dead link to AVPlayer (via the
        // resolve cache) and waste a swap round proving it bad
        // a second time.
        if let failedURL = currentResolvedURL {
            playbackRejects[track.playbackKey, default: []].insert(failedURL.absoluteString)
#if os(iOS)
            if failedURL.isFileURL {
                Task { await MusicCacheManager.shared.removeEntry(forFileURL: failedURL) }
            }
#endif
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "播放链",
            message: "引擎链失败，已回退兼容模式：《\(track.name)》",
            detail: "原因：\(reason)\n回退后按兼容模式（AVPlayer + 处理 tap）重新解析，本曲封顶 320k 以保证处理生效；其他歌曲不受影响。")
        FeedbackCenter.shared.show("引擎链失败，已回退兼容模式", kind: .failure)
        let resumeAt = progress > 3 ? progress : nil
        startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                     preserveTrackQualityOverride: true,
                     autoAdvance: currentStartWasAutoAdvance)
    }

    /// Engine-chain twin of `observePlaybackFailure`'s watchdog: a
    /// reader blocked on a dead network never reports failure, so a
    /// position that has not moved in 12 s counts as a bad source and
    /// re-resolves (excluding this URL).
    private func observeEngineFailure(track: Track, url: URL, generation: Int,
                                      startPosition: TimeInterval) {
        playbackWatchdog?.cancel()
        let seekGenerationAtLoad = seekGeneration
        playbackWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled, generation == self.resolveGeneration,
                  // A user seek inside the window legitimately moves
                  // the position back near the start; only a load that
                  // never moved counts as stalled.
                  seekGenerationAtLoad == self.seekGeneration,
                  self.activeBackend == .engine, self.isPlaying,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            let position = self.backendPosition
            if position <= startPosition + 0.3 {
                self.retryAfterBadSource(track: track, url: url, generation: generation,
                                         reason: "12 秒没有音频进度")
            }
        }
    }

    /// 0.1 s position ticker for the engine chain (the AVPlayer
    /// periodic observer does not fire without an item). Runs the same
    /// coarse body as the AVPlayer observer.
    private func startEngineTicker(generation: Int) {
        engineTickerTask?.cancel()
        engineTickerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, generation == self.resolveGeneration,
                      self.activeBackend == .engine else { return }
                // 暂停即停表：此前暂停后仍 10 Hz 空转唤醒
                // 主线程。恢复播放时 backendPlay 重启。
                guard self.isPlaying else { return }
                self.handlePositionTick()
                // 后台 0.5 Hz 唤醒；仅在曲末预备窗口、过渡进行中
                // 或 seek 保持期间保持 4 Hz（衔接判定需要细粒度）。
                let backgroundFastLane = self.transitionOwnsGain
                    || self.lyricSeekTarget != nil
                    || (self.duration > 0
                        && self.duration - self.backendPosition <= 30)
                let intervalMs = self.isInBackground
                    ? (backgroundFastLane ? 250 : 2000)
                    : 100
                try? await Task.sleep(for: .milliseconds(intervalMs))
            }
        }
    }

    /// Stops and detaches the AVPlayer item and its observers. Shared
    /// by track changes and chain switches.
    private func detachAVPlayerItem() {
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
    }

    /// Stops whichever chain is active (track change, queue end).
    private func stopActiveBackend() {
        detachAVPlayerItem()
        enginePlayer?.stop()
        engineTickerTask?.cancel()
        engineTickerTask = nil
        activeBackend = .avPlayer
        currentResolvedURL = nil
    }
#endif

    /// Mid-playback stall recovery (#125): a position frozen ≥8 s
    /// while playing (away from the end, not seeking) hands the
    /// track to retryAfterBadSource — reject the URL, re-resolve,
    /// resume at the frozen position (≤4 rounds, then skip/stop
    /// with the real reason; never a silent freeze).
    /// 墙钟判据（Coda 借鉴 #2）：锚点记录（墙钟时刻，
    /// 播放位置）；播放中墙钟推进 ≥8 秒而位置推进
    /// 不足期望（墙钟×倍速）的 50% 即判定卡住——
    /// 涓流式慢速推进（位置每 tick 微动、旧判据下
    /// 反复重置冻结计时）与引擎账目陈旧（位置源
    /// 本身冻结）都被墙钟比对捕获。恢复管线与
    /// 拒绝语义（拒绝 URL、≤4 轮、触发后抑制
    /// 20 秒）不变。
    @ObservationIgnored fileprivate var stallAnchorWall: Date?
    @ObservationIgnored fileprivate var stallAnchorPosition: TimeInterval = -1
    @ObservationIgnored fileprivate var stallRecoverySuppressedUntil: Date = .distantPast
    /// Standby player holding the handoff pre-buffer probe so
    /// the next asset and its connection are warm at the swap
    /// (#125). The probe item is discarded at consume time;
    /// the main chain mounts a fresh item (#126).
    @ObservationIgnored fileprivate var standbyPlayer: AVPlayer?
    /// Last handoff preparation duration; widens the next prepare
    /// window when resolutions run slow.
    @ObservationIgnored fileprivate var lastPrepareDuration: TimeInterval = 0
    /// Recent pre-resolve durations feeding the handoff
    /// budget's adaptive P95 (see AutoMixHandoffBudget).
    @ObservationIgnored private var resolveDurationSamples: [TimeInterval] = []

    private func recordResolveDuration(_ seconds: TimeInterval) {
        resolveDurationSamples.append(seconds)
        if resolveDurationSamples.count > 20 {
            resolveDurationSamples.removeFirst(resolveDurationSamples.count - 20)
        }
    }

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
        ].joined(separator: ",")
        return [track.playbackKey, mode.rawValue, sourceIDs, accountState]
            .joined(separator: "|")
    }
#endif

    func selectQuality(_ quality: AudioQuality) {
        guard let track = currentTrack else { return }
        let resumeAt = progress
        // Store the menu tier (.higher is the legacy 320k alias) so
        // the picker's checkmark compares equal to the selection.
        trackQualityOverride = quality.menuTier
        // Re-resolve the playing track at the new tier right away:
        // startPlaying clears the badge to 检测中, snapshots the
        // selection/request, and the resolver republishes the
        // served tier (provider label first, measurement after).
        startPlaying(
            track,
            indexUnchanged: true,
            resumeAt: resumeAt,
            preserveTrackQualityOverride: true
        )
    }

    // MARK: - Engine

    private let engine = AVPlayer()

    /// Live playback position straight from the active chain, for smooth
    /// per-frame karaoke highlighting (the published `progress` is
    /// intentionally coarse).
    var livePlaybackTime: TimeInterval {
        // Nothing loaded yet (cold-start restore still resolving the
        // source): the chains report 0, but the lyric basis must stay on
        // the restored position (`progress`), not jump to the song start
        // and then leap forward when the restore seek lands.
        guard backendHasItem else { return progress }
        return backendPosition
    }

    /// 系统面（锁屏/控制中心/灵动岛经 Now Playing）的时间锚点：
    /// 与歌词同一引擎实时位置。粗粒度 `progress` 只供 UI，
    /// 不再供给系统面——此前锚点取 progress 可滞后真实位置
    /// 约半秒，且新曲发布把 elapsed 写 0，系统在解析窗口内
    /// 从 0 外推，锁屏进度与声音对不上。
    var nowPlayingAnchorElapsed: TimeInterval { livePlaybackTime }

    /// 锚点速率：只在真正出声时为播放速率；解析中或续播
    /// seek 未落地时为 0，系统停在锚点不外推假进度，seek
    /// 落地后由 reanchorSystemSurfaces 以落点重新锚定。
    var nowPlayingAnchorRate: Double {
        (isPlaying && backendHasItem && !isRestoringSeek)
            ? Double(playbackRate) : 0
    }

    /// seek 落地后的统一重锚：系统面无条件以引擎落点重写
    /// elapsed+rate（不等歌词行变化才纠正），歌词面强制
    /// 刷新并重启采样环。四处表面（播放页歌词、锁屏、
    /// 灵动岛、控制中心）从同一锚点出发。
    private func reanchorSystemSurfaces(landed: TimeInterval) {
        NowPlayingManager.shared.reanchor(elapsed: landed, rate: nowPlayingAnchorRate)
        #if os(iOS)
        refreshSystemLyricSurfaces()
        #endif
        restartLyricSampling()
    }

    private var isInBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    // MARK: Backend dispatch
    //
    // Every transport/position touchpoint goes through these helpers so
    // the AVPlayer chain and the engine chain stay behaviorally
    // identical (NowPlaying, lyrics and persistence read one position).

    /// Position reported by whichever chain is active.
    private var backendPosition: TimeInterval {
#if os(iOS)
        if activeBackend == .engine, let enginePlayer {
            return enginePlayer.currentTime
        }
#endif
        let t = engine.currentTime().seconds
        return t.isFinite ? t : progress
    }

    /// Whether the active chain has a loaded track (vs. still resolving).
    private var backendHasItem: Bool {
#if os(iOS)
        if activeBackend == .engine {
            return enginePlayer?.hasLoadedTrack ?? false
        }
#endif
        return engine.currentItem != nil
    }

    /// Whether the active chain is audibly advancing right now.
    private var backendIsAudiblyPlaying: Bool {
#if os(iOS)
        if activeBackend == .engine {
            return enginePlayer?.isPlaying ?? false
        }
#endif
        return engine.timeControlStatus != .paused
    }

    /// Whether audio is actually rendering (not merely requested):
    /// AVPlayer's `.playing` state, or the engine chain playing with
    /// audio scheduled ahead. Listening-time accrual keys off this so
    /// buffering stalls do not count as listened time.
    private var backendIsRenderingAudio: Bool {
#if os(iOS)
        if activeBackend == .engine {
            return (enginePlayer?.isPlaying ?? false) && !isBuffering
        }
#endif
        return engine.timeControlStatus == .playing
    }

    /// Resting gain of the active chain: unity for the
    /// engine chain (its resident gain lives on the deck
    /// mixer), the resident home gain for the AVPlayer
    /// chain (B tier: the fallback chain carries the
    /// resident normalization too, so a backend switch
    /// does not jump in level).
    private var chainRestingGain: Float {
#if os(iOS)
        return activeBackend == .engine ? 1 : min(primaryTrimGain, 1)
#else
        return 1
#endif
    }

    /// Fade gain of the active chain (1 = unity on iOS; the system owns
    /// output volume, fades only dip below unity briefly).
    private var backendGain: Float {
        get {
#if os(iOS)
            if activeBackend == .engine { return enginePlayer?.gain ?? 1 }
#endif
            return engine.volume
        }
        set {
#if os(iOS)
            if activeBackend == .engine {
                enginePlayer?.setGain(newValue)
                return
            }
#endif
            engine.volume = newValue
        }
    }

    private func backendPlay() {
#if os(iOS)
        if activeBackend == .engine {
            // Rate changes while paused do not reach the time-pitch
            // node (the didSet only applies while playing).
            enginePlayer?.setRate(playbackRate)
            enginePlayer?.play()
            // 暂停时停掉的引擎 ticker 在恢复时重启。
            startEngineTicker(generation: resolveGeneration)
            return
        }
#endif
        engine.play()
        engine.rate = playbackRate
    }

    private func backendPause() {
#if os(iOS)
        if activeBackend == .engine {
            enginePlayer?.pause()
            return
        }
#endif
        engine.pause()
    }

    private func backendSetRate(_ rate: Float) {
#if os(iOS)
        if activeBackend == .engine {
            enginePlayer?.setRate(rate)
            return
        }
#endif
        engine.rate = rate
    }

    // MARK: - Lyrics synchronization (MeloX host wiring)
    //
    // MeloX's views derive focus from `PlayerStore.estimatedProgress()`
    // (this service's `karaokeTime`) plus the synchronizer's transition
    // scheduling. PlayerService only owns the seek-target hold (so lyrics
    // stay on the requested position while AVPlayer catches up), the
    // seek-revision bumps that re-anchor the synchronizer, and the system
    // surfaces' current-line feed (lock screen / Live Activity / lyrics
    // notifications), computed with MeloX's own timeline.

    /// Seek target the engine has not landed on yet. While set, lyric time
    /// stays optimistically anchored at the target and engine samples are
    /// ignored for the time basis. The deadline is a backstop: a seek that
    /// never lands releases the target instead of pinning lyrics forever.
    @ObservationIgnored private var lyricSeekTarget: (target: TimeInterval, deadline: Date)?
    /// Post-seek drift verification (Coda's multi-point recheck):
    /// after a seek lands, the landing anchor is projected
    /// forward by accumulated playing time and compared against
    /// the engine position at 0.4/1.2/3.0 s checkpoints. Drift
    /// beyond 0.12 s (stall recovery, decode gap, rate change)
    /// forces a hard lyric re-anchor instead of letting the
    /// sweep run offset until the next seek. Projection
    /// accumulates only while playing, so pauses freeze both
    /// sides and never manufacture drift.
    // 检查点按播放时钟（accumulatedPlaying）推进
    // （F4-13）：暂停期投影与引擎同冻结，墙钟推进
    // 会白白烧掉检查点，恢复后的偏移无人复核。
    @ObservationIgnored private var seekVerification: (trackKey: String, anchorPosition: TimeInterval,
                                   accumulatedPlaying: TimeInterval, lastSampleDate: Date,
                                   wasPlaying: Bool,
                                   checkpoints: [TimeInterval])?
    @ObservationIgnored private var lyricSamplingTask: Task<Void, Never>?
    /// Double guard with `resolveGeneration` for lyric loads: a superseded
    /// request may not publish even within the same track generation.
    @ObservationIgnored private var lyricsRequestID = UUID()

    /// Optimistic lyric alignment for a seek: anchor lyric time at the
    /// target now; the sampling loop releases the hold once the engine
    /// lands (or the deadline passes).
    private func beginLyricSeek(to seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lyricSeekTarget = (seconds, Date().addingTimeInterval(5))
        // A new seek supersedes any verification still running
        // for the previous landing.
        seekVerification = nil
        lyricSeekRevision &+= 1
        updateSystemLyric()
        // The sampler may be sleeping until the next lyric transition;
        // restart it so the hold is polled at 100 ms until it lands.
        restartLyricSampling()
    }

    /// Starts post-seek drift verification from a landed
    /// position. Called at every seek-landing release site; the
    /// sampling loop runs the checkpoints.
    private func beginSeekVerification(landed: TimeInterval) {
        guard landed.isFinite, let trackKey = currentTrack?.playbackKey else { return }
        seekVerification = (trackKey: trackKey, anchorPosition: landed,
                            accumulatedPlaying: 0, lastSampleDate: Date(),
                            wasPlaying: isPlaying,
                            checkpoints: [0.4, 1.2, 3.0])
        // Wake the sampler now so the first checkpoint is not
        // left to whatever sleep the loop was in (the hold's
        // 100 ms polling usually covers this, but landing paths
        // outside the hold must not rely on it).
        restartLyricSampling()
    }

    /// Runs due drift checkpoints against the engine position.
    /// Returns how soon the sampler should wake for the next
    /// checkpoint, or nil when no verification is pending.
    private func runSeekVerification(enginePosition: TimeInterval) -> TimeInterval? {
        guard var verification = seekVerification else { return nil }
        guard verification.trackKey == currentTrack?.playbackKey, !isScrubbing else {
            seekVerification = nil
            return nil
        }
        let now = Date()
        let delta = max(0, now.timeIntervalSince(verification.lastSampleDate))
        verification.lastSampleDate = now
        // Credit the interval by the state it was spent in (the
        // previous sample's), not the state at its end: a
        // pause→resume inside one long sampler sleep must not
        // bill the paused seconds as playing time and fake a
        // drift spike at the next checkpoint.
        if verification.wasPlaying {
            verification.accumulatedPlaying += delta * Double(playbackRate)
        }
        verification.wasPlaying = isPlaying
        let projected = verification.anchorPosition + verification.accumulatedPlaying
        let drift = enginePosition - projected
        // F4-13：检查点与投影同走播放时钟，暂停期
        // 不消耗检查点，恢复播放后继续复核。
        while let checkpoint = verification.checkpoints.first,
              verification.accumulatedPlaying >= checkpoint {
            verification.checkpoints.removeFirst()
            if abs(drift) > 0.12 {
                lyricSeekRevision &+= 1
                updateSystemLyric()
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "歌词同步",
                    message: "seek 后漂移复核触发重锚",
                    detail: "复核点 \(checkpoint)s，漂移 \(String(format: "%+.3f", drift))s，引擎 \(String(format: "%.3f", enginePosition))s，投影 \(String(format: "%.3f", projected))s")
                verification.anchorPosition = enginePosition
                verification.accumulatedPlaying = 0
            }
        }
        seekVerification = verification.checkpoints.isEmpty ? nil : verification
        guard let next = verification.checkpoints.first else { return nil }
        // 暂停期播放时钟不走：不安排检查点唤醒，靠
        // 采样环 5 秒背靠背与恢复播放时的同步重启
        // （resumeWithFade → refreshLyricsSync）续查。
        guard isPlaying else { return nil }
        return max(0.05, (next - verification.accumulatedPlaying) / max(Double(playbackRate), 0.5))
    }

    /// Re-anchors lyric surfaces at the engine position and forces the
    /// MeloX synchronizer to recompute focus immediately.
    func refreshLyricsSync() {
        lyricSeekRevision &+= 1
        updateSystemLyric()
        restartLyricSampling()
    }

    /// Transition-driven sampling: releases landed seek holds and keeps
    /// the system lyric surfaces on the current line. The in-player
    /// views run on MeloX's own synchronizer; this loop only feeds
    /// system surfaces. Returns how long the sampling task should sleep
    /// before the next sample: until the next lyric transition (or the
    /// next Live Activity compact-scroll heartbeat), 100 ms while a
    /// seek hold is outstanding, and a 1 s backstop while paused or
    /// without lyrics. State changes (play/pause, seek, track change,
    /// lyric load) refresh the surfaces synchronously and restart the
    /// sampler, so the long sleeps never delay a visible update.
    private func sampleLyricClock() -> TimeInterval {
        guard !isScrubbing else { return 0.25 }
        let seconds = backendPosition
        guard seconds.isFinite else { return 1 }
        if let pending = lyricSeekTarget {
            if Date() > pending.deadline {
                if isRestoringSeek {
                    // A cold-start restore seek can legitimately take
                    // longer than the hold deadline (ready-wait plus a
                    // network range request). Its completion always
                    // re-anchors, so extend the hold instead of snapping
                    // lyrics back to the not-yet-seeked engine time.
                    lyricSeekTarget = (pending.target, Date().addingTimeInterval(5))
                    return 0.1
                }
                // The seek never landed: void its completion and hand time
                // back to the engine.
                lyricSeekTarget = nil
                if seekInFlight {
                    seekGeneration &+= 1
                    seekInFlight = false
                    drainSeek()
                }
                lyricSeekRevision &+= 1
                beginSeekVerification(landed: seconds)
            } else if !seekInFlight, !isRestoringSeek, abs(seconds - pending.target) <= 0.6 {
                lyricSeekTarget = nil
                lyricSeekRevision &+= 1
                beginSeekVerification(landed: seconds)
            }
        }
        // Post-seek drift checkpoints: wake in time for the next
        // one even when the next lyric transition is far away.
        let verificationWake = runSeekVerification(enginePosition: seconds)
        let position = updateSystemLyric()
        if lyricSeekTarget != nil { return 0.1 }
        // 暂停/无歌词时 5 秒背靠背即可：播放、seek、换歌、
        // 歌词加载都会同步刷新并重启采样环，长睡不延迟
        // 任何可见更新（此前 1 秒空转）。seek 复核检查点
        // 按播放时钟推进（F4-13），暂停期不消耗、恢复后由同步重启续查。
        guard isPlaying, !lyricsStore.lyrics.isEmpty else {
            return verificationWake.map { min(5, $0) } ?? 5
        }
        var delay: TimeInterval = 1
        if let nextTransitionTime = position.nextTransitionTime {
            let adjustedNow = karaokeTime
                + AppSettings.shared.effectiveLyricsAdvanceTime(for: lyricsStore.lyrics)
            let remaining = (nextTransitionTime - adjustedNow)
                / max(Double(playbackRate), 0.5)
            // A stall (buffering) makes this wake early; the next
            // sample recomputes the remainder, so early is harmless.
            delay = min(max(remaining, 0.05), 30)
        }
        #if os(iOS)
        if lyricsLiveActivityController.needsCompactScrollHeartbeat {
            let heartbeatDelay = Self.liveActivityHeartbeatInterval
                - Date().timeIntervalSince(lastLiveActivityPushAt)
            delay = min(delay, max(heartbeatDelay, 0.05))
        }
        #endif
        if let verificationWake {
            delay = min(delay, verificationWake)
        }
        return delay
    }

    /// Restarts the sampling task so it samples immediately and then
    /// sleeps until the next scheduled wake-up. No-op before the task
    /// is first created in `init`.
    private func restartLyricSampling() {
        guard lyricSamplingTask != nil else { return }
        lyricSamplingTask?.cancel()
        lyricSamplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = self.sampleLyricClock()
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// Live Activity compact-scroll heartbeat cadence. Only used while
    /// the current line's compact text actually needs scrolling (the
    /// widget interpolates between pushed distances; it cannot advance
    /// the scroll on its own).
    private static let liveActivityHeartbeatInterval: TimeInterval = 2

    /// Computes the highlighted line with MeloX's timeline and, on change
    /// (or a play/pause flip), feeds the lock screen, Live Activity and
    /// lyrics notifications. Before the first timed line starts, falls
    /// back to the first line so system surfaces never show a stale
    /// placeholder.
    @discardableResult
    private func updateSystemLyric() -> LyricPlaybackPosition {
        let lines = lyricsStore.lyrics
        let advance = AppSettings.shared.effectiveLyricsAdvanceTime(for: lines)
        let position = LyricPlaybackTimeline.position(at: karaokeTime + advance, in: lines)
        let newID = position.highlightedLyricID
        let newText = newID.flatMap { id in lines.first { $0.id == id }?.text }
            ?? lines.first?.text
        let lineChanged = newID != highlightedLyricID
        let textChanged = newText != lastSystemLyricText
        let playingChanged = isPlaying != lastSystemLyricPlaying
        // Assign only on change: these are @Observable-tracked and the sampler runs
        // at 10 Hz.
        if highlightedLyricID != newID { highlightedLyricID = newID }
        lastSystemLyricPlaying = isPlaying
        #if os(iOS)
        if lineChanged || textChanged {
            lastSystemLyricText = newText
            NowPlayingManager.shared.updateCurrentLyric(newText)
        }
        // Live Activity progress is state-driven (the widget's
        // ProgressView extrapolates from the pushed interval): refresh
        // it on line and play-state changes. The only periodic push
        // left is the compact-scroll heartbeat, and only while the
        // current line's compact text overflows and is still
        // travelling; the controller additionally drops pushes whose
        // scroll distance barely moved.
        let heartbeatDue = isPlaying
            && lyricsLiveActivityController.needsCompactScrollHeartbeat
            && Date().timeIntervalSince(lastLiveActivityPushAt)
                >= Self.liveActivityHeartbeatInterval
        if lineChanged || textChanged || playingChanged || heartbeatDue {
            pushSystemLyricSurfaces(lines: lines, highlightedID: newID)
        }
        #endif
        // A line or play-state change moves the next transition (or
        // starts/stops the clock): reschedule the sampler now instead
        // of letting it sleep on the old timetable. When this runs
        // inside the sampler itself, the restart simply replaces the
        // current task with one that resamples immediately.
        if lineChanged || textChanged || playingChanged {
            restartLyricSampling()
        }
        return position
    }

    #if os(iOS)
    private func pushSystemLyricSurfaces(lines: [LyricLine], highlightedID: LyricLine.ID?) {
        EnergyDiagnostics.shared.noteLiveActivityPush()
        lastLiveActivityPushAt = Date()
        let song = currentTrack.map { Song(track: $0, neteaseID: resolvedNeteaseLyricID) }
        // 高亮行按 advance 提前量计算（highlightedID 已含），
        // 但 Live Activity 的进度条必须用引擎真实位置：此前
        // 传 advance 调整后的进度，灵动岛进度被提前量顶偏，
        // 与声音和锁屏对不上。
        lyricsLiveActivityController.update(
            song: song, lyrics: lines, highlightedID: highlightedID,
            isPlaying: isPlaying, progress: livePlaybackTime, duration: duration,
            artworkData: lyricArtworkData, settings: AppSettings.shared)
        lyricsNotificationController.update(
            song: song, lyrics: lines, highlightedID: highlightedID,
            isPlaying: isPlaying, settings: AppSettings.shared)
    }

    /// Forces a Live Activity / notification refresh (artwork arrived,
    /// settings flipped) without waiting for the next line change.
    func refreshSystemLyricSurfaces() {
        pushSystemLyricSurfaces(lines: lyricsStore.lyrics, highlightedID: highlightedLyricID)
        NowPlayingManager.shared.refreshLockScreenMetadata()
        // A settings flip may have just enabled compact scrolling;
        // reschedule so heartbeat wakes start without waiting out
        // the current transition sleep.
        restartLyricSampling()
    }

    private func fetchLyricArtwork(for track: Track) {
        guard lyricArtworkKey != track.playbackKey else { return }
        lyricArtworkKey = track.playbackKey
        lyricArtworkData = nil
        Task { [weak self] in
            guard let url = track.album.picUrl?.resizedImageURL(256),
                  let image = await ImageCache.shared.image(for: url),
                  let data = image.jpegData(compressionQuality: 0.8) else { return }
            await MainActor.run {
                guard let self, self.currentTrack?.playbackKey == track.playbackKey else { return }
                self.lyricArtworkData = data
                self.refreshSystemLyricSurfaces()
            }
        }
    }
    #endif

    @ObservationIgnored private var timeObserver: Any?
    /// Interval the installed periodic observer currently
    /// runs at, so the background fast lane can reinstall
    /// only on an actual cadence change.
    @ObservationIgnored private var installedObserverInterval: TimeInterval = 0
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var resolveGeneration = 0
    /// Only the newest track may own resolver/lyrics work.  Cancelling the
    /// previous tasks also prevents rapid next/previous taps from keeping
    /// several source requests, AVAsset probes and lyric parsers alive at once.
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    private struct QualityAvailabilityCacheEntry {
        let expiresAt: Date
        let qualities: [AudioQuality]
    }
    @ObservationIgnored private var qualityAvailabilityCache: [String: QualityAvailabilityCacheEntry] = [:]
    /// Tiers confirmed per track (and source / account state), kept across launches.
    @ObservationIgnored private var knownQualityTiers: [String: Set<String>] = {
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
    @ObservationIgnored private var pendingSeek: TimeInterval?
    /// 续播时正处在「先 seek 后放声」的窗口内：此时引擎时间还是 0，
    /// 歌词和进度都必须以 `progress`（恢复的位置）为准。
    @ObservationIgnored private var isRestoringSeek = false
    /// URLs already found to be 30-second previews, per track, so the re-resolve asks for another one.
    @ObservationIgnored private var previewRejects: [String: Set<String>] = [:]
    /// 同一首歌最近的解析时间。部分音源每次解析都会生成新地址，
    /// 基于 URL 的去重拦不住，这里用次数上限兜底，避免
    /// 「解析 → 播放失败 → 再解析」的循环拖垮 CPU。
    @ObservationIgnored private var resolveBursts: [String: [Date]] = [:]
    /// URLs that failed inside AVPlayer (HTTP error, HTML body, unreadable stream): excluded when re-resolving.
    @ObservationIgnored private var playbackRejects: [String: Set<String>] = [:]
    /// Observes the current item; a failed item must trigger a source switch instead of a silent stop.
    @ObservationIgnored private var itemFailureObserver: NSObjectProtocol?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var playbackWatchdog: Task<Void, Never>?
    @ObservationIgnored private var consecutiveFailures = 0

    // MARK: - Background handoff (曲末衔接)
    //
    // A track that ends in the background must not start its source
    // resolution at the end event: once the audio stops, iOS can
    // suspend the app within seconds and the network resolve (LX JS
    // sources especially) may never finish, which reads as "下一首
    // 卡住 / 直接结束播放". Instead the next track is resolved and
    // its player prepared while the current one still has ~20 s to
    // play, under a background task that is held until the next
    // track produces audio. The pre-resolve runs the exact same
    // `resolveStream` path as a normal start and caches its result,
    // so the LX pre-resolution work and this handoff share one
    // resolution and one cache instead of resolving twice.

    /// The outcome of resolving one track's stream, independent of
    /// who asked (normal start vs. background pre-resolve).
    private struct ResolvedStream {
        let url: URL
        var servedQuality: String?
        var providerLabel: String?
        var measuredTier: String?
        var sourceLabel: String?
        var platform: String?
        /// User notices collected during a silent (pre-resolve) run;
        /// replayed when the cached stream is actually consumed.
        var notices: [String] = []
#if os(macOS)
        var trialInfo = false
        var durationMs: Int?
        var level: String?
#endif
    }

    private enum StreamResolution {
        case resolved(ResolvedStream)
        /// Same track resolved too often in 30 s (preview churn).
        case burstBlocked(count: Int)
        /// No LX source and no usable official account.
        case noSourceAvailable
        /// Source resolution threw and no fallback rescued it.
        case failed(Error)
        /// Resolution finished without a playable URL.
        case noURL(detail: String?)
        /// The caller lost interest mid-resolve (track changed).
        case superseded
    }

    /// A next track resolved ahead of its start (AVPlayer chain):
    /// its asset is warmed and a standby-only probe item is
    /// pre-buffered so the end-of-track switch is a local start,
    /// not a network wait. The probe item itself is never handed
    /// to the main player — an AVPlayerItem that has been
    /// associated with one AVPlayer cannot be associated with
    /// another (#126 crash), so the main chain always builds a
    /// fresh item from the warmed asset.
    private struct PreparedNext {
        let trackKey: String
        let requestedQuality: AudioQuality
        let sourceMode: PlaybackSourceMode
        let stream: ResolvedStream
        let preparedAt: Date
        /// Standby-owned pre-buffer probe; discarded at consume
        /// time, never mounted on the main player.
        var avItem: AVPlayerItem?
        var avAsset: AVURLAsset?
        /// Byte-mirror loader riding the prepared asset
        /// (Coda borrow #8); retained here because the
        /// resource-loader delegate is not retained.
        var mirrorLoader: MirroringResourceLoader?
        var mirrorEntryID: String?

        /// Signed source URLs expire; a preparation older than this
        /// is re-resolved instead of trusted.
        var isFresh: Bool { Date().timeIntervalSince(preparedAt) < 150 }
    }

    private struct ConsumedPrepared {
        let stream: ResolvedStream
        let asset: AVURLAsset?
        var mirrorLoader: MirroringResourceLoader? = nil
        var mirrorEntryID: String? = nil
        /// Forward buffer the standby probe had accumulated when
        /// it was discarded (diagnostic; the fresh main item
        /// refills from the warmed asset).
        let standbyBufferedSeconds: Double
    }

    @ObservationIgnored private var preparedNext: PreparedNext?
    /// Byte-mirror session riding the current AVPlayer item
    /// (Coda borrow #8). The loader is retained here; the
    /// entry ID routes slice/completion bookkeeping to
    /// MusicCacheManager.
    @ObservationIgnored private var activeMirrorLoader: MirroringResourceLoader?
    @ObservationIgnored private var activeMirrorEntryID: String?

    /// Ends the current mirror session: transfers stop and
    /// an incomplete mirror falls back to the background
    /// download when its cache slice had passed.
    private func retireActiveMirror() {
#if os(iOS)
        activeMirrorLoader?.invalidate()
        activeMirrorLoader = nil
        if let entryID = activeMirrorEntryID {
            activeMirrorEntryID = nil
            Task { await MusicCacheManager.shared.abandonMirror(entryID: entryID) }
        }
#endif
    }

    /// Builds a mirrored asset for a resolved remote stream
    /// when the music cache wants the file; nil means stream
    /// directly (cache off, already cached, preview, file
    /// URL, or engine chain).
    private func makeMirroredAsset(track: Track, url: URL,
                                   requestedQuality: AudioQuality,
                                   stream: ResolvedStream) async
        -> (asset: AVURLAsset, loader: MirroringResourceLoader, entryID: String)? {
#if os(iOS)
        guard !url.isFileURL,
              url.pathExtension.lowercased() != "m3u8",
              stream.servedQuality?.lowercased() != "preview",
              let mirroredURL = MirroringResourceLoader.mirroredURL(for: url),
              let session = await MusicCacheManager.shared.beginMirror(
                  track: track,
                  requestedQuality: requestedQuality,
                  streamURL: url,
                  servedQuality: stream.servedQuality,
                  providerLabel: stream.providerLabel,
                  sourceLabel: stream.sourceLabel,
                  platform: stream.platform) else {
            return nil
        }
        let entryID = session.entryID
        let loader = MirroringResourceLoader(
            originalURL: url,
            mirrorFileURL: session.fileURL
        ) { statusCode, mimeType in
            Task {
                await MusicCacheManager.shared.completeMirror(
                    entryID: entryID, statusCode: statusCode, mimeType: mimeType)
            }
        }
        let asset = Self.needsPreciseTiming(url)
            ? AVURLAsset(url: mirroredURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            : AVURLAsset(url: mirroredURL)
        loader.attach(to: asset)
        return (asset, loader, entryID)
#else
        return nil
#endif
    }
    /// 切歌分片错峰（#138 P8）：起播关键路径（解析→
    /// 出声）先行，非关键同窗任务延后到出声后分片
    /// 执行，切歌瞬间不与首帧/首声抢主线程与连接池。
    /// 分片只改调度时机，不改任何任务内容与语义：
    /// 打卡上报内容、看门狗/预备窗、后台口径不变。
    /// 时序：出声后 打卡收尾 +350ms → 打卡开始
    /// +500ms（链内）→ LX 预解析下一首 +700ms →
    /// 动态封面合成 +1200ms（NowPlayingManager 前
    /// 台分片）→ 音乐缓存落盘 +1800ms → LX 预解析
    /// 下下首 +2600ms。
    private enum TrackChangeSlice {
        static let scrobbleFinish: Duration = .milliseconds(350)
        static let scrobbleStart: Duration = .milliseconds(500)
        static let preResolveNext: Duration = .milliseconds(700)
        static let musicCache: Duration = .milliseconds(1800)
        /// 第二片在第一片后追加等待（累计出声后
        /// 约 +2600ms）。
        static let preResolveSecond: Duration = .milliseconds(1900)
        /// 待命探针分片：预备窗剩余充足时探针挂载
        /// 延后，剩余不足时立即挂载保衔接。
        static let standbyProbe: Duration = .milliseconds(2500)
        static let standbyProbeMinRemaining: TimeInterval = 30
    }

    /// 切歌分片任务（LX 预解析两片）：新切歌取消
    /// 旧片，防快速连切时旧分片叠加执行。
    @ObservationIgnored private var trackChangeSliceTask: Task<Void, Never>?

    @ObservationIgnored private var preResolveTask: Task<Void, Never>?
    /// playbackKey of the track the in-flight pre-resolve targets.
    @ObservationIgnored private var preResolveTargetKey: String?
    /// Last pre-resolve failure per track, so a failing source is
    /// retried on a backoff instead of every position tick (which
    /// would also burn the track's resolve-burst budget before its
    /// real start).
    @ObservationIgnored private var preResolveFailure: (key: String, at: Date)?
    /// Safety net for a missed end-of-track event (either chain).
    @ObservationIgnored private var endWatchdogTask: Task<Void, Never>?
    /// resolveGeneration whose end event was already handled, so the
    /// watchdog can never double-advance.
    @ObservationIgnored private var endHandledGeneration = -1
    @ObservationIgnored private var lastTrackEndedAt: Date?
    /// The current start came from an automatic advance (track end /
    /// skip), not a user tap: failures retry once, then skip.
    @ObservationIgnored private var currentStartWasAutoAdvance = false
    @ObservationIgnored private var autoAdvanceRetriesUsed = 0
    /// Set when an auto-advance start is waiting for its first audio;
    /// the first-audio hooks release the handoff background task.
    @ObservationIgnored private var handoffAwaitingFirstAudio = false
#if os(iOS)
    @ObservationIgnored private var handoffBackgroundTask: UIBackgroundTaskIdentifier = .invalid
#endif
    @ObservationIgnored private var scrobbled = false
    @ObservationIgnored private var startScrobbled = false
    @ObservationIgnored private var listeningSeconds: TimeInterval = 0
    @ObservationIgnored private var listeningAnchor: TimeInterval?
    @ObservationIgnored private var listeningStartTask: Task<(trackID: Int, sourceID: Int)?, Never>?
    @ObservationIgnored private var listeningFinishTask: Task<Void, Never>?
    /// Seconds of the current listening session already sent to NetEase
    /// (pause/background segments report incrementally; the final settle
    /// only sends the remainder, so a session is never double-counted).
    @ObservationIgnored private var listeningReportedSeconds: Int = 0
    /// Segments whose scrobble failed even after the silent retry.
    /// Each carries its own track/source pair, so a later flush can
    /// re-send it without touching the then-current session. Capped
    /// so a long outage cannot grow this without bound.
    @ObservationIgnored private var pendingScrobbleSegments: [(
        trackID: Int, sourceID: Int, seconds: Int, interrupted: Bool
    )] = []
#if os(iOS)

    private struct OfficialAudio {
        let url: URL
        let quality: String
        let sourceLabel: String
    }
#endif
    @ObservationIgnored private var runtimeStarted = false

    private init() {
        // 冷启动打点的 t0 锚点：本单例在场景搭建期最早被触达
        // （根视图 @StateObject 初始化），在此落定进程启动时刻。
        StartupTiming.anchorProcessStart()
        engine.actionAtItemEnd = .pause
        sleepTimer.onDeadlineReached = { [weak self] in
            self?.pause()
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
        autoPlayEnabled = UserDefaults.standard.bool(forKey: "player.autoPlay")
        // One-time cleanup of the deleted crossfade
        // settings keys (Coda borrow #9).
        UserDefaults.standard.removeObject(forKey: "player.crossfade")
        UserDefaults.standard.removeObject(forKey: "player.crossfadeDuration")
        // #91 冷启动迷你栏首帧在场：单曲快照的纯状态应用在
        // init 内同步完成（只读本地文件+解码一首歌，不触碰
        // 音频会话/远程命令中心）。此前快照应用在首帧后的
        // startRuntime→restoreState 里，首帧 currentTrack 仍
        // 为空，迷你栏要等运行时启动后才挂载。系统面副作用
        // （Now Playing 元数据、歌词加载）仍留在 restoreState。
        applyLaunchSnapshotState()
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
        // 后台下载会话尽早接回（Coda 借鉴 #5）：系统
        // 唤醒交付的完成事件在此补投。
        BackgroundDownloadService.shared.activate()
        // AutoMix 引擎为 Coda 移植（规划器/自动化/分析/
        // 智能顺序整套）；启动记一行来源，真机日志可核对。
        DiagnosticLogStore.shared.append(
            level: .info,
            category: "自动过渡",
            message: "Coda AutoMix 引擎已加载",
            detail: "TransitionPlanner/TransitionAutomation/TrackAnalyzer/QueueOrderSelector 移植自 Coda（AGPL-3.0），分析版本 v\(TrackAnalysis.currentVersion)")
        let queueCheck = PlaybackQueuePlan.runSelfChecks()
        DiagnosticLogStore.shared.append(
            level: queueCheck.passed == queueCheck.total ? .info : .warning,
            category: "队列规则自检",
            message: "队列规则自检 \(queueCheck.passed)/\(queueCheck.total) 通过",
            detail: "Play Next 插入/移动、拖动、跳播、修剪、删除重映射、追加、周期、推进决策九组规则")
        let autoMixCheck = AutoMixSelfChecks.runSelfChecks()
        DiagnosticLogStore.shared.append(
            level: autoMixCheck.passed == autoMixCheck.total ? .info : .warning,
            category: "自动过渡",
            message: "AutoMix 自检 \(autoMixCheck.passed)/\(autoMixCheck.total) 通过",
            detail: autoMixCheck.failures.isEmpty
                ? "规划器退化链/ride 上限/seam 纪律、意图 standDown、自动化连续性、乐谱落点、几何钳制、默认配置回归"
                : "未通过：\(autoMixCheck.failures.joined(separator: "；"))")
        do {
            let mixOptions: AVAudioSession.CategoryOptions = UserDefaults.standard.bool(forKey: "moumusic.mixWithOthers") ? [.mixWithOthers] : []
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: Self.audioSessionMode, policy: Self.audioSessionPolicy(mixing: !mixOptions.isEmpty), options: mixOptions)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to activate audio session: \(error)")
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // 回前台恢复：频谱分析（仍受条可见性门控）、
                // 0.1 秒位置观察、低延迟 IO buffer、后台延后
                // 的动态封面补生成。
                AudioSpectrum.shared.setAppInForeground(true)
                guard let self else { return }
                self.installTimeObserver()
                self.applyIOBufferDuration(background: false)
                NowPlayingManager.shared.resumePendingDynamicArtwork()
                DiagnosticLogStore.shared.append(
                    level: .info, category: "后台治理",
                    message: "回前台：已恢复前台工作集",
                    detail: "位置观察 0.1s、IO buffer 0.02s、频谱分析随条可见性、动态封面补生成、歌词同步恢复")
                DiagnosticLogStore.shared.append(
                    level: .info, category: "能耗计数",
                    message: "后台区间能耗计数（回前台结算）",
                    detail: EnergyDiagnostics.shared.snapshotAndReset())
                guard self.currentTrack != nil else { return }
                // Reanchor from the engine after background suspension; a
                // projected clock may span missed engine events.
                self.sampleLyricClock()
                self.refreshLyricsSync()
                // Complete any lyric race whose supplemental
                // sources were deferred in the background.
                self.lyricsStore.refreshDeferredLyricsIfNeeded()
                // After suspension (e.g. LiveContainer) the lock-screen
                // lyric may lag the engine; rewrite the current line once
                // from the reanchored cursor.
                NowPlayingManager.shared.refreshLockScreenMetadata()
            }
        }

        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // 进后台治理：停频谱 FFT 并卸引擎 tap
                    // （EQ 在 AVPlayer tap 内先于分析执行，
                    // 不受影响）、位置观察降 0.5 Hz、IO buffer
                    // 放大、全状态周期落盘停（只剩 10 秒位置
                    // 落盘）、动态封面只读缓存不生成、歌词
                    // 视图同步与跑马灯/轮换随 scenePhase 停。
                    // 后台保留：音频渲染、曲末 30 秒预备窗口、
                    // 10 秒位置落盘、锁屏歌词行变化推送。
                    AudioSpectrum.shared.setAppInForeground(false)
                    self.installTimeObserver()
                    self.applyIOBufferDuration(background: true)
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "后台治理",
                        message: "进后台：已停非必要工作",
                        detail: "频谱 FFT 停+引擎 tap 卸、位置观察 2s、IO buffer 0.15s、全状态周期落盘停、动态封面仅缓存、歌词视图同步停、跑马灯/封面轮换停；保留音频渲染/曲末预备/10 秒位置落盘/锁屏歌词推送")
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "能耗计数",
                        message: "前台区间能耗计数（进后台结算）",
                        detail: EnergyDiagnostics.shared.snapshotAndReset())
                    self.settlePausedListeningSession()
                    // The periodic persist only runs every 5 s while
                    // playing; save once more on the way out so a
                    // background kill cannot lose the latest position.
                    if self.currentTrack != nil {
                        self.savePlaybackProgress()
                    }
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
        // A media-services reset invalidates the audio session and
        // can stop the engine outright; re-activate and rebuild
        // instead of leaving a silent, still-"playing" queue.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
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
        // Route perception (Coda's AirPlay small print,
        // iOS form): every route change journals the new
        // output — name, AirPlay/Bluetooth, output
        // latency — so a seam that sounded late on
        // AirPlay is diagnosable from the log. The
        // latency itself is perception-only: it never
        // moves seam scheduling (Coda v1 records, does
        // not guess).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = reasonValue.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
                DiagnosticLogStore.shared.append(
                    level: .info, category: "音频路由",
                    message: "输出路由变化：\(self.currentOutputRouteName)",
                    detail: String(
                        format: "原因 %@，AirPlay %@，蓝牙 %@，输出延迟 %.0fms（仅感知层，不改 seam 调度）",
                        reason.map { "\($0)" } ?? "未知",
                        self.isAirPlayRoute ? "是" : "否",
                        self.isBluetoothRoute ? "是" : "否",
                        self.outputLatencySeconds * 1000))
            }
        }
        // Processing toggles (EQ on/off, balance/vocal leaving or
        // returning to neutral) switch the playing chain so processing
        // applies at full quality on the engine chain and plain
        // playback returns to AVPlayer.
        NotificationCenter.default.addObserver(
            forName: MoumusicEqualizer.processingStateDidChangeNotification,
            object: MoumusicEqualizer.shared, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileProcessingBackend()
            }
        }
        #endif

        // The position observer owns only coarse state (progress
        // thumb, duration correction, fade self-healing, handoff
        // upkeep). Lyric time is fed by the transition-scheduled
        // sampling loop below; this observer never rewrites a lyric
        // sample. Cadence: 0.1 s in the foreground, 2 s in the
        // background — the background body needs nothing finer
        // (handoff windows are tens of seconds wide, the lock
        // screen extrapolates from the Now Playing anchor), and a
        // 10 Hz main-runloop wakeup all night is pure drain.
        installTimeObserver()

        statusObservation = engine.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.updateListeningTime()
                #if os(iOS)
                // On the engine chain buffering comes from pump events
                // (and the ticker's stall backstop); AVPlayer's status
                // describes an item that is not playing.
                guard self.activeBackend == .avPlayer else { return }
                #endif
                self.isBuffering = self.engine.timeControlStatus == .waitingToPlayAtSpecifiedRate
                if self.engine.timeControlStatus == .playing {
                    self.handoffFirstAudioReached()
                }
                if self.engine.timeControlStatus == .playing, !self.isBuffering,
                   !self.isScrubbing, self.lyricSeekTarget == nil {
                    self.lyricSeekRevision &+= 1
                    self.updateSystemLyric()
                }
            }
        }

        lyricSamplingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = self.sampleLyricClock()
                try? await Task.sleep(for: .seconds(delay))
            }
        }

        NowPlayingManager.shared.attach(to: self)
        restoreState()
    }

    /// (Re)installs the AVPlayer periodic observer at the cadence
    /// for the current app state. Exactly one observer exists at
    /// any time: the old token is removed before the new one is
    /// added, so foreground/background flips can never stack
    /// duplicate observers.
    private func installTimeObserver() {
        if let timeObserver {
            engine.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        #if os(iOS)
        // Background cadence is 2 s: every consumer of the tick
        // (handoff windows tens of seconds wide, stall checks
        // keyed on Date deltas, the lock screen extrapolating
        // from the Now Playing anchor) tolerates it, and the
        // main-runloop wakeups halve versus the old 1 Hz. The
        // last 30 s run a 0.25 s fast lane (mirroring the
        // engine ticker) so short transitions still trigger on
        // time instead of being truncated or skipped.
        let interval = desiredObserverInterval()
        #else
        let interval = 0.1
        #endif
        installedObserverInterval = interval
        timeObserver = engine.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: interval, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePositionTick()
            }
        }
    }

    #if os(iOS)
    private func desiredObserverInterval() -> TimeInterval {
        guard UIApplication.shared.applicationState == .background else {
            return 0.1
        }
        let remaining = duration > 0 ? duration - livePlaybackTime : .infinity
        return remaining <= 30 ? 0.25 : 2.0
    }
    #endif

    @ObservationIgnored private var lastAppliedIOBufferDuration: TimeInterval = -1

    /// IO buffer sizing by app state. The background value
    /// (0.15 s) cuts the real-time render thread's wakeup rate
    /// roughly an order of magnitude versus the low-latency
    /// foreground value; nothing audible changes (the extra
    /// latency only shifts output timing, and the position
    /// anchors read the player timeline, not the output clock).
    /// Applied only on state flips so a playing engine is not
    /// reconfigured repeatedly; the per-tick recoverIfStopped
    /// backstop covers a graph that hiccups on the switch.
    private func applyIOBufferDuration(background: Bool) {
        #if os(iOS)
        // Foreground 20 ms: music playback cannot hear the
        // extra 10 ms versus the old 10 ms buffer, and the
        // render thread wakes half as often.
        let target: TimeInterval = background ? 0.15 : 0.02
        guard target != lastAppliedIOBufferDuration else { return }
        lastAppliedIOBufferDuration = target
        try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(target)
        #endif
    }

    /// Coarse position body shared by the AVPlayer periodic
    /// observer and the engine-chain ticker: progress publishing,
    /// position persistence, fade self-healing and duration
    /// correction. Lyric time is fed by the transition-scheduled
    /// sampler, never by this tick.
    private func handlePositionTick() {
        EnergyDiagnostics.shared.notePositionTick()
        #if os(iOS)
        // Enter/leave the background fast lane as the track
        // end approaches or recedes (seek back).
        if activeBackend == .avPlayer,
           desiredObserverInterval() != installedObserverInterval {
            installTimeObserver()
        }
        #endif
        sleepTimer.fireIfDue()
        // Listening time accumulates by wall-clock difference
        // (systemUptime anchor), so its cadence does not
        // affect the total; keep it on every tick. The tick
        // itself runs at 0.1 s foreground / 2 s background
        // (0.25 s in the last-30 s fast lane), so no further
        // thinning happens here.
        updateListeningTime()
        if isScrubbing {
            // 拖动手势被打断时 onEnded 可能不来：预览停滞超过 5 秒
            // 视为拖动已结束，交还引擎，避免歌词时钟冻结在拖动位置。
            guard Date().timeIntervalSince(lastScrubPreviewAt) > 5 else { return }
            isScrubbing = false
            refreshLyricsSync()
        }
        let seconds = backendPosition
        guard seconds.isFinite else { return }

        #if os(iOS)
        // Engine-chain stall backstop: a reader pull blocked on the
        // network cannot emit buffering events, so a frozen position
        // while playing (away from the track end) reads as buffering.
        if activeBackend == .engine {
            if isPlaying, lyricSeekTarget == nil, !isRestoringSeek,
               duration <= 0 || seconds < duration - 1 {
                if abs(seconds - engineStallPosition) > 0.05 {
                    engineStallPosition = seconds
                    engineStallSince = nil
                    if engineStallBuffering {
                        // Position is advancing again; clear only what
                        // the stall backstop set (pump events remain
                        // the primary buffering signal).
                        engineStallBuffering = false
                        isBuffering = false
                    }
                } else if let since = engineStallSince {
                    if Date().timeIntervalSince(since) > 0.8 {
                        engineStallBuffering = true
                        isBuffering = true
                    }
                } else {
                    engineStallSince = Date()
                }
            } else {
                engineStallPosition = seconds
                engineStallSince = nil
            }
        }
        #endif

        // Position is enqueued to disk every second while
        // playing (background serial queue), so a force-quit
        // (no willTerminate, possibly no background save
        // either) restores to about a second of the kill
        // point. Skipped during seek holds, when the chain
        // still reports the pre-seek position. Background
        // playback stretches the interval to 10 s (the
        // enter-background / pause / track-change saves still
        // land immediately), so the 1 Hz atomic write stops
        // pinning the SoC awake all night.
        if isPlaying, lyricSeekTarget == nil, !isRestoringSeek,
           Date().timeIntervalSince(lastPositionPersistAt) >= (isInBackground ? 10 : 1) {
            persistPosition(seconds, synchronous: false)
        }

        // Self-healing: once no fade is running, the audible state must match what the UI says
        // (an interrupted fade used to leave the song playing after "pause", or silent after play).
        if Date() > fadeDeadline {
            if !isPlaying, backendIsAudiblyPlaying {
                backendPause()
                backendGain = chainRestingGain
                // 暂停落定后以链的实际位置冻结歌词，避免停在淡出前的位置。
                progress = livePlaybackTime
                updateSystemLyric()
            } else if isPlaying, abs(backendGain - chainRestingGain) > 0.01, !transitionOwnsGain {
                // An active transition ramp owns the gain;
                // the self-heal must not pull the incoming
                // deck to unity mid-overlap (review P1-1).
                // The target is the chain's resting gain
                // (resident level on the AVPlayer chain).
                backendGain = chainRestingGain
            }
        }

        // 音源给出的音频长度有时和曲库元数据不一致（例如解析到了另一版
        // 录音）。只信曲库时长会让「已播放」超过「总时长」，进度条也会溢出。
        // 真实音频更长时以它为准，更新一次即可。
        let itemSeconds: TimeInterval = {
            #if os(iOS)
            if activeBackend == .engine { return enginePlayer?.duration ?? 0 }
            #endif
            return engine.currentItem?.duration.seconds ?? 0
        }()
        if itemSeconds.isFinite, itemSeconds > 1,
           itemSeconds > duration + 0.75,
           let track = currentTrack {
            duration = itemSeconds
            NowPlayingManager.shared.updateMetadata(for: track, duration: itemSeconds)
            if progress > itemSeconds { progress = itemSeconds }
        }

        // Deepen the forward buffer once audio is flowing: the
        // cold start keeps the streaming default for a fast
        // first sound, then a 60 s target lets AVPlayer fetch
        // in bursts and let the radio sleep between them
        // instead of trickling for the whole track.
        if activeBackend == .avPlayer, isPlaying,
           let item = engine.currentItem,
           item.preferredForwardBufferDuration < 60 {
            item.preferredForwardBufferDuration = 60
        }

        updateStallRecovery(position: seconds)

        // Background handoff upkeep runs on the corrected duration:
        // pre-resolve the next track inside the last 20 s, arm the
        // end watchdog inside the last 3 s.
        updateHandoffPreparation(position: seconds)

        // The scrubber does not need per-tick publishes. Half a
        // second is still smoother than the eye needs. While a seek
        // is in flight the thumb stays at the requested target
        // instead of bouncing back to the pre-seek position.
        let displayPosition = lyricSeekTarget?.target ?? seconds
        // After an engine-chain track end the queue-end path reset
        // progress to 0; do not bounce it back to the end position.
        let suppressEndedPublish = {
            #if os(iOS)
            return enginePlaybackEnded && !isPlaying
            #else
            return false
            #endif
        }()
        // 后台把进度发布门放宽到约 0.5 Hz（与 2 s tick 对齐）：
        // 锁屏进度由系统按锚点外推，不依赖发布频率；前台
        // 保持 0.45 的细腻度。
        if !suppressEndedPublish, abs(displayPosition - progress) > (isInBackground ? 1.9 : 0.45) {
            progress = displayPosition
            NowPlayingManager.shared.updateElapsed(
                nowPlayingAnchorElapsed,
                rate: nowPlayingAnchorRate
            )
            // 全状态落盘（编码最多 1000 首队列）后台不再周期
            // 执行：后台只保留 10 秒级的位置文件落盘（上方
            // persistPosition），全状态靠曲目变化、暂停与进
            // 后台瞬间的即时保存兜底。
            if isPlaying, !isInBackground,
               Date().timeIntervalSince(lastProgressPersistAt) >= 5 {
                savePlaybackProgress()
            }
        }
    }


    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    @ObservationIgnored var isScrubbing = false
    /// 最近一次拖动预览的时间：手势被打断时靠它识别残留的 isScrubbing。
    @ObservationIgnored private var lastScrubPreviewAt = Date.distantPast

    #if os(iOS)
    @ObservationIgnored private var wasPlayingBeforeInterruption = false

    private func handleMediaServicesReset() {
        DiagnosticLogStore.shared.append(
            level: .warning, category: "后台衔接",
            message: "媒体服务已重置，恢复音频链",
            detail: "播放链：\(activeBackend == .engine ? "engine" : "player")，\(isPlaying ? "播放中" : "暂停中")")
        activateAudioSession()
        guard currentTrack != nil else { return }
        if activeBackend == .engine {
            enginePlayer?.recoverAfterMediaReset()
        } else if isPlaying, engine.currentItem != nil,
                  engine.timeControlStatus == .paused {
            // AVPlayer usually survives a reset; if it came back
            // paused mid-track, press play again. A failed item
            // still routes through the bad-source fallback.
            backendPlay()
        }
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                // The system already silenced us; sync our state and UI.
                // The engine chain also pauses its node explicitly so
                // its timeline freezes instead of drifting.
                if activeBackend == .engine { enginePlayer?.pause() }
                // A timed deck start cannot survive the freeze
                // (its host-time target passes while silenced),
                // and the adopt poll must not adopt into the
                // silence: settle now so the transition re-arms
                // cleanly after the resume.
                if engineTransitionScheduled, !engineTransitionAdopted {
                    settleEngineTransition(cancelled: true)
                }
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
            }
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            guard wasPlayingBeforeInterruption, options.contains(.shouldResume) else { return }
            wasPlayingBeforeInterruption = false
            activateAudioSession()
            if activeBackend == .engine {
                // A timed deck start cannot survive an
                // interruption (its host-time target passes
                // while frozen); settle it so the transition
                // re-arms cleanly after the resume.
                if engineTransitionScheduled, !engineTransitionAdopted {
                    settleEngineTransition(cancelled: true)
                }
                // The system may have stopped the engine and flushed
                // its scheduled buffers while we were interrupted;
                // resumeAfterInterruption rebuilds the pump at the
                // frozen position instead of pressing play on a
                // dead graph.
                enginePlayer?.resumeAfterInterruption()
            } else {
                backendPlay()
            }
            isPlaying = true
            refreshLyricsSync()
            NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "中断结束，已恢复播放",
                detail: "播放链：\(activeBackend == .engine ? "engine" : "player")，位置 \(String(format: "%.1f", progress)) 秒")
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
        let startIndex = track.flatMap { startTrack in
            tracks.firstIndex { $0.playbackKey == startTrack.playbackKey }
        }
        play(tracks: tracks, source: source, startAtIndex: startIndex, context: context)
    }

    /// Occurrence-accurate entry point: `startAtIndex` is the
    /// tapped row's index in `tracks` (the full, unfiltered
    /// context list), so duplicate songs start at the exact
    /// occurrence tapped. `shuffleOrder` is the detail pages'
    /// shuffle-play button: it turns shuffle on and walks a
    /// shuffled effective order over the untouched original list.
    func play(tracks: [Track], source: PlaySource, startAtIndex: Int?,
              context: PlayContext? = nil, shuffleOrder: Bool = false) {
        guard !tracks.isEmpty else { return }
        userPlayBeganToken += 1
        if let context { recordRecent(context) }
        isFMMode = false
        queue = tracks
        self.source = source
        playNextIndices = []
        pendingCycleOrder = nil
        if shuffleOrder {
            shuffleEnabled = true
        }
        if shuffleEnabled {
            // An explicit tapped song leads the shuffled order; a
            // plain play-all starts from a random entry.
            let startQueueIndex = startAtIndex.flatMap {
                tracks.indices.contains($0) ? $0 : nil
            } ?? Int.random(in: tracks.indices)
            var rest = tracks.indices.filter { $0 != startQueueIndex }
            rest.shuffle()
            effectiveOrder = [startQueueIndex] + rest
            currentIndex = 0
        } else {
            effectiveOrder = Array(tracks.indices)
            currentIndex = startAtIndex.flatMap {
                tracks.indices.contains($0) ? $0 : nil
            } ?? 0
        }
        startEffectivePosition(currentIndex, autoAdvance: false)
    }

    func playTrack(_ track: Track) {
        if let position = effectiveOrder.firstIndex(where: {
            queue[$0].playbackKey == track.playbackKey
        }) {
            userPlayBeganToken += 1
            jumpToEffectivePosition(position)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// 「下一首播放」（Play Next，#135）：把曲目插到当前
    /// 曲之后一位（生效序 currentIndex + 1），下一首立即
    /// 播它，口径对齐 Apple Music（官方支持文档：长按
    /// 单曲/专辑/歌单选 Play Next 即紧跟当前曲播放）。
    ///
    /// 语义细则：
    /// - 连续点多次 Play Next：每次都插在当前曲正后方
    ///   一位，后点的先播（与 Apple Music 一致的 LIFO）；
    ///   整组插入（专辑/歌单）组内保持原顺序成块。
    /// - 重复曲目：永远新插入一份出现位置，不移动队列
    ///   里已有的同一首（与 Apple Music 一致）；队列行以
    ///   生效序位置为标识，重复出现互不冲突。
    /// - 无正在播放（空队列/未起播）：整批成为队列并从
    ///   第一首开始播放（Apple Music 空闲时点 Play Next
    ///   直接起播；随机开启时第一首领衔、其余洗牌，与
    ///   play 的显式起点口径一致），来源上下文透传，
    ///   最近播放记录不丢。
    /// - 随机模式：插入位置恒在生效序当前曲之后一位，
    ///   play-next 块在随机开关切换时保持紧跟当前曲
    ///   （toggleShuffle 已按块保留），播完块内曲目后
    ///   回到随机待播序。
    /// - FM 漫游中：插进 FM 即将播放队列最前方（下一首
    ///   漫游曲之前），不退出漫游，与 addToQueue 的 FM
    ///   尾部排听相对。
    /// - 插入后立即重算下一首准备：LX 预解析窗口（下
    ///   2 首）与曲末衔接/交叉淡化的下一首推导都按新
    ///   生效序现读（peekNextTrack/peekUpcomingTracks
    ///   实时推导），并主动触发一次衔接准备重算，旧
    ///   下一首的预备在下一 tick 前即被新目标取代，
    ///   不会误播旧下一首。
    func playNext(_ tracks: [Track], source: PlaySource = .none,
                  context: PlayContext? = nil,
                  collectionTitle: String? = nil) {
        guard !tracks.isEmpty else { return }
        if isFMMode {
            fmUpcoming.insert(contentsOf: tracks, at: 0)
#if os(iOS)
            refreshLXPreResolves()
#endif
            updateHandoffPreparation(position: livePlaybackTime)
            showPlayNextFeedback(tracks: tracks, collectionTitle: collectionTitle)
            return
        }
        if currentTrack == nil || effectiveOrder.isEmpty || currentIndex < 0 {
            play(tracks: tracks, source: source, startAtIndex: 0, context: context)
            showPlayNextFeedback(tracks: tracks, collectionTitle: collectionTitle)
            return
        }
        insertPlayNextEntries(tracks)
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        updateHandoffPreparation(position: livePlaybackTime)
        showPlayNextFeedback(tracks: tracks, collectionTitle: collectionTitle)
    }

    /// 队列内行「下一首播放」的移动语义（#135，对齐
    /// Apple Music 在 Playing Next 里把曲目提到下一首
    /// 的口径）：把生效序 `position` 处的待播出现位置
    /// 移到当前曲之后一位，成为 play-next 块的新块首，
    /// 块内其余曲目相对顺序不变。当前行、已播行与
    /// 已经是下一首的行不移动（菜单层对这三类隐藏
    /// 该项，此处守卫兜底：播放推进后位置语义变化
    /// 时静默不动作）。移动只改生效序，原始队列顺序
    /// 不变，与拖动重排同口径。
    func moveToPlayNext(atPosition position: Int) {
        guard let planned = PlaybackQueuePlan.moveToPlayNext(
            order: effectiveOrder, block: playNextIndices,
            currentIndex: currentIndex, position: position) else { return }
        let track = queue[effectiveOrder[position]]
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        updateHandoffPreparation(position: livePlaybackTime)
        showPlayNextFeedback(tracks: [track], collectionTitle: nil)
    }

    /// Play Next 操作反馈：单曲报歌名，整组报集合名
    /// 与首数。长歌名不手工截断——反馈条统一两行
    /// 上限、超长由系统省略，与既有反馈同口径。
    private func showPlayNextFeedback(tracks: [Track], collectionTitle: String?) {
        if tracks.count == 1, let track = tracks.first {
            FeedbackCenter.shared.show(
                String(localized: "下一首播放：\(track.name)"), kind: .success)
        } else if let collectionTitle, !collectionTitle.isEmpty {
            FeedbackCenter.shared.show(
                String(localized: "下一首播放：《\(collectionTitle)》（\(tracks.count) 首）"),
                kind: .success)
        } else {
            FeedbackCenter.shared.show(
                String(localized: "下一首播放（\(tracks.count) 首）"), kind: .success)
        }
    }

    /// Insert a track right after the current one.
    /// 播放页 ••• 的既有入口，语义并入 playNext（#135）：
    /// 反馈文案随之统一为「下一首播放：歌名」；
    /// playNow 时插入后立即切到它（空闲起播情形下
    /// playNext 已起播，不再二次推进）。
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        let wasIdle = !isFMMode
            && (currentTrack == nil || effectiveOrder.isEmpty || currentIndex < 0)
        playNext([track])
        if playNow, !wasIdle {
            advanceToNext(userInitiated: true)
        }
    }

    /// 长按菜单「加入播放列表」：往后排听——曲目追加到
    /// 播放队列尾部稍后听（随机开启时批内洗牌，与自动
    /// 续播同口径）。无当前播放时整批成为队列并开始
    /// 播放，与 addToPlayNext 的空队列语义一致。操作后
    /// 反馈条提示已加入播放列表。FM 漫游中排进 FM 即将
    /// 播放队列尾部（不退出漫游）；空队列时整批成队列
    /// 播放并透传来源上下文（最近播放记录不丢）。
    func addToQueue(_ tracks: [Track], source: PlaySource = .none,
                    context: PlayContext? = nil) {
        guard !tracks.isEmpty else { return }
        if isFMMode {
            fmUpcoming.append(contentsOf: tracks)
            FeedbackCenter.shared.show(
                String(localized: "已加入播放列表（\(tracks.count) 首）"), kind: .success)
            return
        }
        if currentTrack == nil || effectiveOrder.isEmpty {
            play(tracks: tracks, source: source, context: context)
            FeedbackCenter.shared.show(String(localized: "已加入播放列表"), kind: .success)
            return
        }
        let base = queue.count
        queue.append(contentsOf: tracks)
        var generator = SystemRandomNumberGenerator()
        effectiveOrder = PlaybackQueuePlan.appendedOrder(
            order: effectiveOrder, base: base, count: tracks.count,
            shuffle: shuffleEnabled, using: &generator)
        pendingCycleOrder = nil
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        FeedbackCenter.shared.show(
            String(localized: "已加入播放列表（\(tracks.count) 首）"), kind: .success)
    }

    /// Appends entries to the queue and splices them into the
    /// effective order as the play-next block right after the
    /// current position. Each insertion lands at
    /// currentIndex + 1 (#135, Apple Music Play Next
    /// semantics): a later insertion plays before earlier
    /// ones (LIFO), while one batch keeps its internal
    /// order. `playNextIndices` always mirrors the block in
    /// play order (block head first), which the jump and
    /// shuffle paths rely on.
    ///
    /// `afterExistingBlock` keeps the pre-#135 FIFO landing
    /// (behind the whole block) for the similar-songs radio:
    /// a radio batch must not leapfrog tracks the user
    /// explicitly queued with Play Next.
    private func insertPlayNextEntries(_ tracks: [Track],
                                       afterExistingBlock: Bool = false) {
        guard !tracks.isEmpty else { return }
        let base = queue.count
        queue.append(contentsOf: tracks)
        let newIndices = Array(base..<(base + tracks.count))
        // 顺序规则走纯函数层（Coda 借鉴 #6）。
        let planned = PlaybackQueuePlan.insertPlayNext(
            order: effectiveOrder, block: playNextIndices,
            currentIndex: currentIndex, newIndices: newIndices,
            afterExistingBlock: afterExistingBlock)
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
    }

    /// 长按拖动调整即将播放的顺序。`toOffset` 是即将播放列表里的目标位置。
    /// 重排只动生效序中当前曲之后的一段，原始顺序保持不变。
    func moveUpcoming(fromOffsets: IndexSet, toOffset: Int) {
        guard let planned = PlaybackQueuePlan.moveUpcoming(
            order: effectiveOrder, block: playNextIndices,
            currentIndex: currentIndex,
            fromOffsets: fromOffsets, toOffset: toOffset) else { return }
        effectiveOrder = planned.order
        playNextIndices = planned.block
        pendingCycleOrder = nil
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    /// 相似歌曲: queues NetEase's similar songs (`/v1/discovery/simiSong`) after the current track.
    func queueSimilarSongs() {
        guard let track = currentTrack else { return }
        Task { @MainActor in
            let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
            var seedID: Int? = (source.isEmpty || ["wy", "163", "netease"].contains(source)) ? track.id : nil
            if seedID == nil { seedID = try? await NeteaseAPI.matchingSong(for: track, requireDuration: false)?.id }
            guard let seedID, let songs = try? await NeteaseAPI.similarSongs(id: seedID, limit: 20), !songs.isEmpty else {
                FeedbackCenter.shared.show("没有找到相似歌曲", kind: .failure)
                return
            }
            let existing = Set(activeQueue.map(\.playbackKey))
            let fresh = songs.map { $0.normalizedForLXPlayback() }.filter { !existing.contains($0.playbackKey) }
            insertPlayNextEntries(fresh, afterExistingBlock: true)
            FeedbackCenter.shared.show("已添加 \(fresh.count) 首相似歌曲到下一首播放", kind: .success)
#if os(iOS)
            refreshLXPreResolves()
#endif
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
        if !backendHasItem {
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

        backendPlay()
        isPlaying = true
        refreshLyricsSync()
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
        persistState()
        return true
    }

    // MARK: Fade in / out (设置 → 播放设置 → 播放暂停淡入淡出)

    @ObservationIgnored private var fadeTask: Task<Void, Never>?
    /// Until this moment a fade owns the player gain; afterwards the gain / pause state must match `isPlaying`.
    @ObservationIgnored private var fadeDeadline = Date.distantPast
    private var fadeEnabled: Bool {
        UserDefaults.standard.object(forKey: "moumusic.fadeEnabled") as? Bool ?? true
    }

    /// Ramps the active chain's gain; `then` runs only if the ramp was not interrupted.
    /// `curve` shapes the ramp for AutoMix entries/exits
    /// (the settings fade curve); nil keeps the plain
    /// linear ramp every other caller expects.
    private func fadeVolume(to target: Float, duration: Double,
                            curve: AutoMixSettingsStore.FadeCurve? = nil,
                            then: (@MainActor () -> Void)? = nil) {
        fadeTask?.cancel()
        fadeDeadline = Date().addingTimeInterval(duration + 0.3)
        guard fadeEnabled, duration > 0 else {
            backendGain = target
            then?()
            return
        }
        let start = backendGain
        fadeTask = Task { @MainActor [weak self] in
            let steps = 16
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: UInt64(duration / Double(steps) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                let progress = Float(step) / Float(steps)
                self.backendGain = start + (target - start)
                    * Self.shapedFadeProgress(progress, curve: curve,
                                              rising: target >= start)
            }
            then?()
        }
    }

    /// Fade-curve shaping: equal power follows the
    /// sin/cos pair the dual-deck automation uses, smooth
    /// eases the same pair with a smoothstep warp, linear
    /// (and nil) is identity. Endpoints stay exact.
    private static func shapedFadeProgress(
        _ progress: Float, curve: AutoMixSettingsStore.FadeCurve?,
        rising: Bool
    ) -> Float {
        switch curve {
        case .equalPower:
            return rising
                ? sin(progress * .pi / 2)
                : 1 - cos(progress * .pi / 2)
        case .smooth:
            let warped = progress * progress * (3 - 2 * progress)
            return rising
                ? sin(warped * .pi / 2)
                : 1 - cos(warped * .pi / 2)
        case .linear, nil:
            return progress
        }
    }

    private func pauseWithFade() {
        cancelTransition()
        isPlaying = false
        AudioSpectrum.shared.reset()
        // 暂停即以当前位置冻结歌词，避免暂停后继续外推。
        updateSystemLyric()
        fadeVolume(to: 0, duration: 0.25) { [weak self] in
            guard let self, !self.isPlaying else { return }
            self.backendPause()
            self.backendGain = self.chainRestingGain
            // 淡出期间链还在走：暂停落定后以实际位置冻结歌词与进度，
            // 否则暂停状态下高亮停在淡出开始前的位置。
            self.progress = self.livePlaybackTime
            self.updateSystemLyric()
            // Persist the frozen position now; the periodic persist
            // stops once paused, so without this the saved position
            // could lag the pause point by up to the persist interval.
            self.savePlaybackProgress()
        }
    }

    private func resumeWithFade() {
        fadeTask?.cancel()
        if fadeEnabled { backendGain = 0 }
        backendPlay()
        isPlaying = true
        // 恢复播放时以当前链位置重锚歌词，避免用暂停前的旧锚点外推。
        refreshLyricsSync()
        fadeVolume(to: chainRestingGain, duration: 0.45)
    }

    func togglePlayPause() {
        guard let track = currentTrack else {
            _ = resumeLastPlayback()
            return
        }
        if isPlaying {
            pauseWithFade()
            handoffAwaitingFirstAudio = false
            endHandoffBackgroundTask(reason: "用户暂停")
        } else if !backendHasItem {
            // Restored session: re-resolve the source and keep the saved position.
            let resumeAt = SettingsManager.shared.resumePlaybackPosition ? pendingSeek : nil
            startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                         preserveTrackQualityOverride: true)
            return
        } else {
            resumeWithFade()
        }
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
    }

    func pause() {
        pauseWithFade()
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
        // A user pause abandons any in-flight handoff; the prepared
        // stream stays cached for the next play.
        handoffAwaitingFirstAudio = false
        endHandoffBackgroundTask(reason: "用户暂停")
    }

    func next() {
        cancelTransition()
        guard autoMixEnabled else {
            advanceToNext(userInitiated: true)
            return
        }
        // Manual skips only micro-fade (~0.3 s) against
        // clicks; the full overlap is for natural ends.
        fadeVolume(to: 0, duration: 0.15) { [weak self] in
            guard let self else { return }
            self.advanceToNext(userInitiated: true)
            self.fadeVolume(to: self.chainRestingGain, duration: 0.3)
        }
    }

    func previous() {
        if isFMMode { return }
        cancelTransition()
        let position = backendHasItem ? livePlaybackTime : progress
        if position > 3 || effectiveOrder.isEmpty || currentIndex <= 0 {
            // Past the first seconds (or already at the first
            // effective entry): restart the current song. Previous
            // never wraps to the end of the queue.
            seek(to: 0)
            return
        }
        if autoMixEnabled {
            fadeVolume(to: 0, duration: 0.15) { [weak self] in
                guard let self, self.currentIndex > 0 else { return }
                self.startEffectivePosition(self.currentIndex - 1, autoAdvance: false)
                self.fadeVolume(to: self.chainRestingGain, duration: 0.3)
            }
            return
        }
        startEffectivePosition(currentIndex - 1, autoAdvance: false)
    }

    /// While the scrubber is dragged, the engine still reports the old
    /// media position. The preview position becomes the lyric time basis
    /// (`karaokeTime`) so focus and word progress preview the drag target
    /// and freeze there until the seek lands.
    func updateScrubPreview(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        lastScrubPreviewAt = Date()
        let target = min(seconds, duration > 0 ? duration : seconds)
        progress = target
        updateSystemLyric()
    }

    /// Seeks so the tapped lyric line becomes current. MeloX displays
    /// lyrics `effectiveLyricsAdvanceTime` early, so the media target is
    /// `line.time - advance`; views must use this entry point (or
    /// replicate the subtraction) instead of seeking to `line.time`.
    func seek(toLyricLine line: LyricLine, completion: (@MainActor () -> Void)? = nil) {
        let advance = AppSettings.shared.effectiveLyricsAdvanceTime(for: lyricsStore.lyrics)
        seek(to: max(line.time - advance, 0), completion: completion)
    }

    @ObservationIgnored private var seekInFlight = false
    /// 作废过期 seek 回调：看门狗或切歌后，旧回调不得再改状态。
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private var seekRetryCount = 0
    @ObservationIgnored private var lastSeekRequestAt = Date.distantPast
    @ObservationIgnored private var queuedSeekTarget: TimeInterval?
    @ObservationIgnored private var queuedSeekCompletions: [@MainActor () -> Void] = []

    /// Chase-style seeking: while one seek is running only the newest target is kept, so scrubbing quickly
    /// never piles up requests on a streaming asset.
    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        guard seconds.isFinite, seconds >= 0 else { return }
        cancelTransition()
        let seconds = duration > 0 ? min(seconds, duration) : seconds
        updateListeningTime()
        listeningAnchor = nil
        isScrubbing = false
        progress = seconds
        seekRetryCount = 0
        guard backendHasItem else {
            // 音源还在解析、链尚无条目：记下目标，条目就绪时由
            // resolveAndLoad 的续播定位执行，避免这次 seek 被吞掉；
            // 回调也排队，条目就绪放声时一并执行。歌词先乐观锚到目标，
            // 续播定位落地时再复核。
            pendingSeek = seconds
            beginLyricSeek(to: seconds)
            NowPlayingManager.shared.updateElapsed(
                seconds,
                rate: isPlaying ? Double(playbackRate) : 0
            )
            if let completion { queuedSeekCompletions.append(completion) }
            return
        }
        // 引擎要过一会儿才真的跳过去：先让歌词乐观锚在目标时间，
        // 落地后由 resync 复核漂移。
        beginLyricSeek(to: seconds)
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
#if os(iOS)
        if activeBackend == .engine, let enginePlayer {
            enginePlaybackEnded = false
            // Engine seek restarts the reader at the target; the landed
            // position is the anchor itself, so the completion re-anchors
            // lyrics exactly like the AVPlayer landing below.
            seekGeneration &+= 1
            let generation = seekGeneration
            enginePlayer.seek(to: target, autoplay: isPlaying) { [weak self] in
                guard let self, self.currentTrack?.playbackKey == trackKey,
                      generation == self.seekGeneration else { return }
                self.seekInFlight = false
                self.seekRetryCount = 0
                if self.queuedSeekTarget == nil {
                    if let pending = self.lyricSeekTarget {
                        let landed = self.backendPosition
                        let resolved = landed.isFinite ? landed : pending.target
                        self.lyricSeekTarget = nil
                        self.progress = resolved
                        self.lyricSeekRevision &+= 1
                        self.beginSeekVerification(landed: resolved)
                        self.updateSystemLyric()
                        self.persistPosition(resolved)
                    }
                    let completions = self.queuedSeekCompletions
                    self.queuedSeekCompletions = []
                    completions.forEach { $0() }
                    self.restoreAudioAfterSeek()
                }
                self.drainSeek()
                self.updateListeningTime()
            }
            return
        }
#endif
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
                    if let pending = self.lyricSeekTarget {
                        let landed = self.engine.currentTime().seconds
                        let resolved = landed.isFinite ? landed : pending.target
                        self.lyricSeekTarget = nil
                        self.progress = resolved
                        self.lyricSeekRevision &+= 1
                        self.beginSeekVerification(landed: resolved)
                        self.updateSystemLyric()
                        self.persistPosition(resolved)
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
        if seekFadeInPending {
            // Repeat-one single-deck restart: the entry
            // fades in on the settings curve instead of
            // snapping back from the fade-out's silence.
            seekFadeInPending = false
            backendGain = 0
            fadeVolume(to: chainRestingGain, duration: 0.8,
                       curve: AutoMixSettingsStore.shared.values.fadeCurve)
        } else if abs(backendGain - chainRestingGain) > 0.01, !transitionOwnsGain {
            // During a transition overlap the ramp owns the main
            // gain; a seek landing (repeat-one restart) must not
            // slam it back to unity over the outgoing tail.
            backendGain = chainRestingGain
        }
#if os(iOS)
        if activeBackend == .engine {
            if enginePlayer?.isPlaying == false { enginePlayer?.play() }
            return
        }
#endif
        if engine.timeControlStatus == .paused { engine.playImmediately(atRate: playbackRate) }
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        shuffleEnabled.toggle()
        pendingCycleOrder = nil
        if shuffleEnabled {
            if currentIndex >= 0, effectiveOrder.indices.contains(currentIndex) {
                // Current song stays pinned at its position: the
                // heard history keeps its order (so Previous walks
                // back through what actually played), the play-next
                // block stays next, everything else shuffles.
                let history = Array(effectiveOrder[...currentIndex])
                let historySet = Set(history)
                let blockSet = Set(playNextIndices)
                var rest = queue.indices.filter {
                    !historySet.contains($0) && !blockSet.contains($0)
                }
                rest.shuffle()
                effectiveOrder = history + playNextIndices + rest
            } else if !queue.isEmpty {
                // A restored queue can exist before the current
                // item is resolved. Build the shuffled order now
                // instead of leaving the queue unwalkable.
                effectiveOrder = Array(queue.indices).shuffled()
                currentIndex = -1
            }
        } else {
            if currentIndex >= 0, effectiveOrder.indices.contains(currentIndex) {
                // Back to the original order, current song pinned;
                // the play-next block stays right after it.
                let currentQueueIndex = effectiveOrder[currentIndex]
                let blockSet = Set(playNextIndices)
                var order = queue.indices.filter { !blockSet.contains($0) }
                if let basePosition = order.firstIndex(of: currentQueueIndex) {
                    order.insert(contentsOf: playNextIndices, at: basePosition + 1)
                    effectiveOrder = order
                    currentIndex = basePosition
                } else {
                    effectiveOrder = Array(queue.indices)
                    currentIndex = currentQueueIndex
                }
            } else if !queue.isEmpty {
                effectiveOrder = Array(queue.indices)
                currentIndex = -1
            }
        }
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        repeatMode = repeatMode.next
        pendingCycleOrder = nil
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    /// Removes one upcoming row (by effective position) from
    /// both the original order and the effective order.
    func removeUpcoming(atPosition position: Int) {
        guard effectiveOrder.indices.contains(position), position > currentIndex else {
            return
        }
        removeQueueEntries([effectiveOrder[position]])
#if os(iOS)
        refreshLXPreResolves()
#endif
    }

    // MARK: - Personal FM

    func startFM() {
        guard !isFMMode || !isPlaying else { return }
#if os(iOS)
        if SettingsManager.shared.homeRecommendationMode == .lx,
           LXSourceStore.shared.selectedSource == nil {
            FeedbackCenter.shared.show("请先在设置 → 自定义音源中启用一个音源", kind: .failure)
            return
        }
#endif
        recordRecent(.fm)
        isFMMode = true
        shuffleEnabled = false
        repeatMode = .off
        queue = []
        effectiveOrder = []
        playNextIndices = []
        pendingCycleOrder = nil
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
                FeedbackCenter.shared.show("请先在设置 → 自定义音源中启用一个音源", kind: .failure)
                endHandoffBackgroundTask(reason: "漫游取歌失败")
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
                FeedbackCenter.shared.show("LX 漫游暂时没有歌曲，请检查网络或更换推荐平台", kind: .failure)
                endHandoffBackgroundTask(reason: "漫游取歌失败")
                return
            }
            let track = fmUpcoming.removeFirst()
            startPlaying(track, indexUnchanged: true, autoAdvance: true)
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
                    FeedbackCenter.shared.show(String(localized: "获取私人漫游数据失败"), kind: .failure)
                    endHandoffBackgroundTask(reason: "漫游取歌失败")
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        guard !fmUpcoming.isEmpty else {
            endHandoffBackgroundTask(reason: "漫游取歌失败")
            return
        }
        let track = fmUpcoming.removeFirst()
        startPlaying(track, indexUnchanged: true, autoAdvance: true)
        if fmUpcoming.count < 1 {
            if let more = try? await NeteaseAPI.personalFM() {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    // MARK: - Advancing

    private func advanceToNext(userInitiated: Bool,
                               startOffset: TimeInterval = 0) {
        if !userInitiated {
            // Hold background time from the advance itself: FM mode
            // fetches its next batch before startPlaying runs, and
            // that fetch must not race app suspension. A fresh
            // auto-advance target also gets its own one-retry budget.
            beginHandoffBackgroundTask(reason: "曲末衔接")
            autoAdvanceRetriesUsed = 0
        }
        if isFMMode {
            Task { await fmAdvance() }
            return
        }
        // 顺序决策走纯函数层（Coda 借鉴 #6）：副作用
        // （自动续播取歌、停播、反馈）留在本层执行。
        switch PlaybackQueuePlan.nextDecision(
            orderCount: effectiveOrder.count, currentIndex: currentIndex,
            repeatMode: repeatMode, shuffleEnabled: shuffleEnabled) {
        case .none:
            return
        case .start(let nextPosition):
            startEffectivePosition(nextPosition, autoAdvance: !userInitiated,
                                   startOffset: startOffset)
            return
        case .wrap(let reshuffle):
            // At the last effective entry. Repeat-one natural
            // ends never reach here (handleItemEnded replays
            // in place); a repeat-one advance is a manual skip
            // or a failure skip, and wraps like repeat-all.
            if reshuffle {
                effectiveOrder = consumeCycleOrder()
            }
            startEffectivePosition(0, autoAdvance: !userInitiated,
                                   startOffset: startOffset)
            return
        case .endOfQueue:
            break
        }
        switch repeatMode {
        case .off:
            if userInitiated {
                FeedbackCenter.shared.show(String(localized: "已经是最后一首了"), kind: .info)
            } else if autoPlayEnabled, autoPlayAvailable {
                // AutoPlay: fetch the next similar batch and keep
                // playing; a failed fetch stops with the real
                // reason instead of retrying forever.
                beginHandoffBackgroundTask(reason: "自动续播取歌")
                autoPlayFetchTask?.cancel()
                autoPlayFetchTask = Task { [weak self] in
                    guard let self else { return }
                    let appended = await self.fetchAndAppendAutoPlayBatch()
                    guard !Task.isCancelled else { return }
                    self.autoPlayFetchTask = nil
                    // The user may have paused while the batch
                    // was fetching: keep the appended songs but
                    // do not restart playback behind their back.
                    guard self.isPlaying else { return }
                    if appended > 0, self.currentIndex + 1 < self.effectiveOrder.count {
                        self.startEffectivePosition(self.currentIndex + 1, autoAdvance: true)
                    } else {
                        self.stopAtQueueEnd()
                    }
                }
            } else {
                stopAtQueueEnd()
            }
        case .all, .one:
            // 已由上方 .wrap 决策处理，不会到达。
            break
        }
    }

    /// Natural queue end with repeat off (and no AutoPlay
    /// batch forthcoming): settle state, lock screen and the
    /// handoff background task together.
    private func stopAtQueueEnd() {
        cancelTransition()
        isPlaying = false
        handoffAwaitingFirstAudio = false
        // 队列自然播完：把进度归零再持久化，下次启动不会又停在
        // 结尾位置（否则会显示成上一次听完时的进度）。
        progress = 0
        refreshLyricsSync()
        NowPlayingManager.shared.updateElapsed(0, rate: 0)
        savePlaybackProgress()
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "队列播完，正常结束",
            detail: "最后一首结束且未开启列表循环，锁屏状态已同步为暂停。")
        endHandoffBackgroundTask(reason: "队列结束")
    }

    // MARK: - AutoPlay （自动续播）

    @ObservationIgnored private var autoPlayFetchTask: Task<Void, Never>?

    /// Prefetch trigger: entering the last two effective
    /// positions with repeat off fetches the next similar batch
    /// early, so the queue page shows the continuation and the
    /// handoff never waits on the network. One retry max.
    private func prefetchAutoPlayIfNeeded() {
        guard autoPlayEnabled, autoPlayAvailable, repeatMode == .off,
              !isFMMode, currentIndex >= 0,
              effectiveOrder.count - currentIndex <= 2,
              autoPlayFetchTask == nil else { return }
        autoPlayFetchTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.fetchAndAppendAutoPlayBatch()
            if !Task.isCancelled { self.autoPlayFetchTask = nil }
        }
    }

    /// Fetches one similar batch seeded by the queue tail and
    /// appends it to both orders. Returns how many songs were
    /// appended. Sources: NetEase official similar songs;
    /// QQ official recommendation batches with same-artist
    /// songs first (that catalogue exposes no per-song
    /// similar endpoint in this app).
    private func fetchAndAppendAutoPlayBatch() async -> Int {
        guard let seed = autoPlaySeedTrack,
              let platform = Self.autoPlayPlatform(for: seed) else { return 0 }
        let existing = Set(activeQueue.map(\.playbackKey))
        var fetched: [Track] = []
        var failureReason: String?
        for attempt in 0..<2 {
            do {
                switch platform {
                case .wy:
                    var seedID: Int? = seed.id > 0 ? seed.id : nil
                    if seedID == nil {
                        seedID = try? await NeteaseAPI.matchingSong(for: seed, requireDuration: false)?.id
                    }
                    guard let seedID else { throw AutoPlayFetchError.noSeed }
                    fetched = try await NeteaseAPI.similarSongs(id: seedID, limit: 20)
                case .tx:
                    let batch = try await LXCatalogService.recommendedTracks(platform: platform, limit: 30)
                    let seedArtists = Set(seed.artists.map(\.name))
                    fetched = batch.sorted { lhs, rhs in
                        let lhsSame = lhs.artists.contains { seedArtists.contains($0.name) }
                        let rhsSame = rhs.artists.contains { seedArtists.contains($0.name) }
                        return lhsSame && !rhsSame
                    }
                case .kg, .kw:
                    // Search-only sources: continue with the
                    // seed artist's catalogue from official
                    // search (no similarity endpoint exists).
                    let artistName = seed.artists.first?.name ?? ""
                    guard !artistName.isEmpty else { throw AutoPlayFetchError.noSeed }
                    fetched = try await LXCatalogService.search(
                        artistName, platform: platform, page: 1, limit: 30)
                case .aggregate:
                    throw AutoPlayFetchError.noSeed
                }
                failureReason = nil
                break
            } catch {
                failureReason = error.localizedDescription
                if attempt == 0 {
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        let fresh = fetched
            .map { $0.normalizedForLXPlayback() }
            .filter { !existing.contains($0.playbackKey) }
        let batch = Array(fresh.prefix(15))
        guard !batch.isEmpty else {
            if let failureReason {
                FeedbackCenter.shared.show("自动续播取歌失败：\(failureReason)", kind: .failure)
            } else {
                FeedbackCenter.shared.show("自动续播没有找到新的相似歌曲", kind: .failure)
            }
            return 0
        }
        appendAutoPlayBatch(batch)
        return batch.count
    }

    private enum AutoPlayFetchError: LocalizedError {
        case noSeed
        var errorDescription: String? { "没有可用的相似歌曲种子" }
    }

    /// Appends an AutoPlay batch to the queue tail. Under
    /// shuffle the batch is internally shuffled; appended
    /// songs are ordinary queue entries (deletable, movable,
    /// covered by pre-resolve and cover prefetch).
    private func appendAutoPlayBatch(_ batch: [Track]) {
        guard !batch.isEmpty else { return }
        let base = queue.count
        queue.append(contentsOf: batch)
        var generator = SystemRandomNumberGenerator()
        effectiveOrder = PlaybackQueuePlan.appendedOrder(
            order: effectiveOrder, base: base, count: batch.count,
            shuffle: shuffleEnabled, using: &generator)
        pendingCycleOrder = nil
        persistState()
#if os(iOS)
        refreshLXPreResolves()
#endif
        DiagnosticLogStore.shared.append(
            level: .info, category: "自动续播",
            message: "已追加 \(batch.count) 首相似歌曲",
            detail: "队列共 \(queue.count) 首，继续播放。")
    }

    /// The next shuffle cycle: a fresh permutation whose first
    /// entry is not the song that just finished the previous
    /// cycle (when the queue holds more than one entry).
    private func makeCycleOrder() -> [Int] {
        var generator = SystemRandomNumberGenerator()
        return PlaybackQueuePlan.cycleOrder(
            queueCount: queue.count, lastPlayed: effectiveOrder.last,
            using: &generator)
    }

    /// The pending cycle order, generated once and shared by
    /// next-track peeking (pre-resolve / cover prefetch) and the
    /// actual wrap, so preparation targets the real landing.
    private func pendingCycleOrderForPeek() -> [Int] {
        if let pendingCycleOrder { return pendingCycleOrder }
        let order = makeCycleOrder()
        pendingCycleOrder = order
        return order
    }

    private func consumeCycleOrder() -> [Int] {
        defer { pendingCycleOrder = nil }
        return pendingCycleOrder ?? makeCycleOrder()
    }

    private func handleItemEnded() {
        // 单曲循环过渡已重启同一条目：旧 playthrough 的
        // 曲末事件在 seek 落地前到达时忽略，避免二次重启。
        // 双 deck 采纳后主 deck 是新一圈的入场曲，其曲末
        // 是真实事件，不在此忽略。
        // A repeat-one overlap's outgoing deck ends on the
        // secondary channel (handled as a transition finish);
        // the primary's end event is always the live lap's.
        endHandledGeneration = resolveGeneration
        lastTrackEndedAt = Date()
        endWatchdogTask?.cancel()
        endWatchdogTask = nil
        var endDetailLines = ["歌曲：《\(currentTrack?.name ?? "-")》"]
#if os(iOS)
        endDetailLines.append("播放链：\(activeBackend == .engine ? "engine" : "player")")
        endDetailLines.append("应用状态：\(UIApplication.shared.applicationState == .background ? "后台" : "前台")")
#endif
        endDetailLines.append("下一首预备：\(preparedNext != nil ? "已备好" : (preResolveTask != nil ? "预解析进行中" : "未预备"))")
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "曲末事件，开始衔接",
            detail: endDetailLines.joined(separator: "\n"))
        scrobbleIfNeeded(completed: true)
        if sleepStopAtTrackEnd || sleepTimer.consumeEndOfCurrentTrack() {
            sleepStopAtTrackEnd = false
            progress = duration
            updateSystemLyric()
            pause()
#if os(iOS)
            stopActiveBackend()
#else
            engine.replaceCurrentItem(with: nil)
#endif
            endHandoffBackgroundTask(reason: "睡眠定时到点")
            return
        }
        if repeatMode == .one, !isFMMode {
            resetListeningSession()
            if let track = currentTrack { beginListeningStart(track: track) }
            seek(to: 0)
            backendPlay()
            isPlaying = true
            // A fresh playthrough of the same generation: the end
            // watchdog must be allowed to guard its end too,
            // and the AutoMix transition may run again on
            // the next lap (review P1-3).
            endHandledGeneration = -1
            transitionBeganGeneration = -1
            return
        }
        advanceToNext(userInitiated: false)
    }

    // MARK: - AutoMix transition （自动过渡，Coda 移植）

    // The transition engine is Coda's AutoMix, ported whole
    // (see Core/Player/CodaAutoMix): `TrackAnalyzer` analyzes
    // both tracks, `TransitionPlanner` (Coda's) decides the
    // hand-over, and `TransitionAutomation` frames drive the
    // engine's two decks — faders, tempo bends, the 4-band
    // automation EQ and the echo-out delay — through the
    // overlap. Queue identity advances at the automation's
    // midpoint, exactly where Coda swaps the current track.
    // Cyanic's settings page maps onto Coda's planner config
    // in `AutoMixSettingsStore.Values.plannerConfig`.

    /// resolveGeneration whose transition already began, so the
    /// per-tick trigger fires once per track.
    @ObservationIgnored private var transitionBeganGeneration = -1
    /// The transition trigger consumed the sleep timer's
    /// end-of-track stop; the natural end must honour it.
    @ObservationIgnored private var sleepStopAtTrackEnd = false

    /// Coda plan for the current generation, computed at the
    /// prepare window from both tracks' analyses. Nil until
    /// computed; the trigger recomputes from stored analyses.
    @ObservationIgnored private var transitionPlan: PlannedTransition?
    @ObservationIgnored private var transitionPlanGeneration = -1
    /// The locked plan fell back for want of the incoming
    /// stream (pre-resolve had confirmed failure at plan
    /// time). If the stream lands later in the same
    /// generation, the plan upgrades instead of keeping
    /// the no-analysis fallback for the whole track.
    @ObservationIgnored private var transitionPlanDegraded = false
    /// Mode/loudness fingerprint the locked plan was
    /// computed under; a mid-track settings change that
    /// alters planning invalidates the plan so the next
    /// tick recomputes (and refreshes the home gains).
    /// First planner gate that cost the current pair
    /// its beat-match (from the plan trace), journalled
    /// when a plan locks.
    @ObservationIgnored private var lastPlanBlockerDetail: String?
    /// Which no-analysis fallback the locked plan took
    /// (固定交叉淡化 / 普通切歌 / 固定模式 / 过渡已关闭),
    /// journalled when a plan locks so the two fallback
    /// settings read differently in the log.
    @ObservationIgnored private var lastPlanFallbackDetail: String?
    @ObservationIgnored private var transitionPlanSettingsKey: String?
    /// Playback key of the incoming track the locked plan
    /// was computed for. Queue edits and smart-order
    /// commits change the next track without changing the
    /// generation, so the plan must rebind when it moves.
    @ObservationIgnored private var transitionPlanIncomingKey: String?
    @ObservationIgnored private var transitionPlanTask: Task<Void, Never>?
    @ObservationIgnored private var transitionOutgoingAnalysis: TrackAnalysis?
    @ObservationIgnored private var transitionIncomingAnalysis: TrackAnalysis?
    /// Incoming track's lyric clock, fetched alongside
    /// its analysis so the planner's vocal-entry guards
    /// see both sides (Coda plans with the incoming
    /// clock; Cyanic previously passed nil).
    @ObservationIgnored private var transitionIncomingLyricTiming:
        TransitionPlanner.PlanContext.LyricTiming?
    /// Pre-rendered segment for this seam, when the plan asks
    /// for a score/stem technique and both files are local.
    @ObservationIgnored private var transitionSegment: TransitionSegment?
    /// Source files the segment was rendered from; the
    /// seam latency measurement reads its reference
    /// windows from them. Cleared with the segment.
    @ObservationIgnored private var transitionSegmentOutgoingFile: URL?
    @ObservationIgnored private var transitionSegmentIncomingFile: URL?

    private func clearTransitionSegment() {
        transitionSegment = nil
        transitionSegmentOutgoingFile = nil
        transitionSegmentIncomingFile = nil
    }
    @ObservationIgnored private var segmentRenderTask: Task<Void, Never>?
    /// Generation whose single-deck fade is in flight, so
    /// cancelTransition can settle it.
    @ObservationIgnored private var singleDeckFadeGeneration = -1
    /// The current start is a single-deck AutoMix entry
    /// (fade in from the silence the fade-out left).
    @ObservationIgnored private var startTransitionEntry = false
    /// Repeat-one single-deck restart: the seek landing
    /// fades in instead of snapping the gain back.
    @ObservationIgnored private var seekFadeInPending = false
    /// The last seam that actually executed, for the
    /// settings page's good/bad feedback marks
    /// (`AutoMixFeedbackLog` corpus). Recorded at each
    /// seam's completion: dual-deck finish, single-deck
    /// fade hand-over, gapless natural end.
    @ObservationIgnored private var lastExecutedSeam: ExecutedSeam?

    private struct ExecutedSeam {
        var planned: PlannedTransition
        var outgoing: Track?
        var incoming: Track?
        var outgoingAnalysis: TrackAnalysis?
        var incomingAnalysis: TrackAnalysis?
        /// splicedSegment / liveOverlap / singleDeckFade / gapless
        var path: String
        var at: Date
    }

    /// Dual-deck seam in flight (identity captured at
    /// scheduling, promoted to `lastExecutedSeam` when
    /// the overlap finishes — by then the queue identity
    /// has already advanced).
    @ObservationIgnored private var pendingExecutedSeam: ExecutedSeam?

    /// Settings-page audition (Coda's seam jump, iOS
    /// form): seek to just before the next seam, leaving
    /// the preparation runway the seam needs — analysis,
    /// deck-B pre-decode and any segment render all run
    /// inside the prepare window ahead of the entry.
    func auditionNextSeam() {
        guard AutoMixSettingsStore.shared.enabled else {
            FeedbackCenter.shared.show("自动过渡未开启", kind: .info)
            return
        }
        guard isPlaying, currentTrack != nil, peekNextTrack() != nil else {
            FeedbackCenter.shared.show("当前没有可试听的过渡", kind: .info)
            return
        }
        let planned = currentTransitionPlan()
        guard let entry = Self.planEntry(planned.plan) else {
            FeedbackCenter.shared.show("下一过渡为无缝直切，没有可试听的衔接", kind: .info)
            return
        }
        let position = livePlaybackTime
        guard entry > position else {
            FeedbackCenter.shared.show("过渡已经开始", kind: .info)
            return
        }
        let rampLead = TransitionAutomation.tempoRamp(for: planned.plan)?.leadSeconds ?? 0
        let runway = max(30, rampLead + 12, AutoMixSettingsStore.shared.prepareLeadSeconds)
        let target = max(entry - runway, 0)
        guard target < position - 1 else {
            FeedbackCenter.shared.show("已经在过渡前的试听位置", kind: .info)
            return
        }
        seek(to: target)
        // Perception-layer countdown: on AirPlay the
        // seam is heard outputLatency after it renders.
        let hearIn = max(entry - target, 0) + outputLatencySeconds
        FeedbackCenter.shared.show(
            String(format: "已跳到过渡前，约 %.0f 秒后听到衔接", hearIn), kind: .success)
    }

    /// Marks the last executed seam into the feedback
    /// corpus (Coda's debug-panel mark, iOS form).
    func markLastSeam(verdict: AutoMixFeedbackEntry.Verdict) {
        guard let seam = lastExecutedSeam else {
            FeedbackCenter.shared.show("还没有可标记的过渡", kind: .info)
            return
        }
        let debugPlan = AutoMixDebugPlan(
            planned: seam.planned,
            outgoing: seam.outgoingAnalysis, incoming: seam.incomingAnalysis)
        let entry = AutoMixFeedbackEntry(
            at: Date(),
            verdict: verdict,
            note: nil,
            outgoing: seam.outgoing.map {
                AutoMixFeedbackEntry.TrackRef(id: $0.id, title: $0.name)
            },
            incoming: seam.incoming.map {
                AutoMixFeedbackEntry.TrackRef(id: $0.id, title: $0.name)
            },
            planned: AutoMixFeedbackEntry.PlanRef(debugPlan),
            executed: AutoMixFeedbackEntry.PlanRef(debugPlan),
            gesture: debugPlan.stemTechnique,
            intent: debugPlan.intentClass,
            path: seam.path,
            overrides: [],
            config: AutoMixFeedbackLog.configFingerprint(
                AutoMixSettingsStore.shared.values.plannerConfig(
                    outgoingBPM: seam.outgoingAnalysis?.bpm)))
        if AutoMixFeedbackLog.append(entry) {
            FeedbackCenter.shared.show(
                verdict == .good ? "已记录：上一过渡好" : "已记录：上一过渡不好",
                kind: .success)
        } else {
            FeedbackCenter.shared.show("反馈记录写入失败", kind: .failure)
        }
    }

    private func recordExecutedSeam(planned: PlannedTransition, path: String) {
        lastExecutedSeam = ExecutedSeam(
            planned: planned,
            outgoing: currentTrack,
            incoming: repeatMode == .one && !isFMMode
                ? currentTrack
                : peekNextTrack()?.normalizedForLXPlayback(),
            outgoingAnalysis: transitionOutgoingAnalysis,
            incomingAnalysis: transitionIncomingAnalysis,
            path: path, at: Date())
    }

    // Dual-deck engine transition state: the incoming track
    // pre-decodes on the engine's secondary deck, starts
    // sample-accurately at the plan's out point, the Coda
    // automation drives both decks across the overlap, queue
    // identity advances at the midpoint, and the outgoing
    // deck stops when the overlap completes. The primary deck
    // is never stopped, seeked or reloaded at the seam.
    @ObservationIgnored private var deckBPreparedGeneration = -1
    @ObservationIgnored private var deckBFailedGeneration = -1
    /// Generation that already spent its one deck-B
    /// re-resolve after a preparation decode failure.
    @ObservationIgnored private var deckBReResolvedGeneration = -1
    /// Track key that already spent its one engine-chain
    /// fresh-URL retry after a decoder failure; cleared
    /// when the engine chain reaches first audio.
    @ObservationIgnored private var engineLoadRetryKey: String?
    @ObservationIgnored private var deckBTrackKey: String?
    @ObservationIgnored private var deckBURL: URL?
    @ObservationIgnored private var deckBOffset: TimeInterval = 0
    @ObservationIgnored private var deckBRequestedQuality: AudioQuality?
    @ObservationIgnored private var deckBQualityCapped = false
    @ObservationIgnored private var deckBProviderQuality: String?
    @ObservationIgnored private var deckBProviderLabel: String?
    @ObservationIgnored private var deckBMeasuredTier: String?
    @ObservationIgnored private var deckBSourceLabel: String?
    @ObservationIgnored private var deckBServedPlatform: String?
    @ObservationIgnored private var deckBNotices: [String] = []
    @ObservationIgnored private var deckBLoadTask: Task<Void, Never>?
    @ObservationIgnored private var engineTransitionScheduled = false
    @ObservationIgnored private var engineTransitionAdopted = false
    @ObservationIgnored private var engineTransitionPlan: PlannedTransition?
    @ObservationIgnored private var engineGainTask: Task<Void, Never>?
    /// Primary deck gain outside a transition: the current
    /// track's Coda loudness trim with headroom reserved
    /// (unity when compensation is off).
    @ObservationIgnored private var primaryDeckHomeGain: Float = 1
    /// The same trim without the headroom reservation:
    /// the AVPlayer chain's resting gain (single deck, no
    /// sum to protect; its volume clamps the boost half
    /// at unity, which the peak guard already made safe).
    @ObservationIgnored private var primaryTrimGain: Float = 1
    /// Incoming deck's home gain for the armed seam.
    @ObservationIgnored private var incomingDeckHomeGain: Float = 1
    /// Silent-tail allowance (seconds) from the current
    /// track's cached analysis: widens the prepare window
    /// so a long silent/faded tail cannot push the
    /// transition trigger past the window.
    @ObservationIgnored private var cachedTailAllowance: TimeInterval = 0

    private var engineTransitionActive: Bool {
        engineTransitionScheduled || engineTransitionAdopted
            || deckBPreparedGeneration == resolveGeneration
            || deckBLoadTask != nil
    }

    /// True while a transition owns the audible gains (armed
    /// overlap, adopted overlap, or single-deck fade): gain
    /// self-heals and entry fades must not fight it.
    private var transitionOwnsGain: Bool {
        engineTransitionScheduled || engineTransitionAdopted
            || singleDeckFadeGeneration == resolveGeneration
    }

    private var autoMixEnergyConstrained: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
            || ProcessInfo.processInfo.thermalState == .serious
            || ProcessInfo.processInfo.thermalState == .critical
    }

    // MARK: - Plan geometry

    /// Outgoing media time where the overlap begins.
    private static func planEntry(_ plan: TransitionPlan) -> TimeInterval? {
        switch plan {
        case .beatMatched(let p): return p.outPoint
        case .crossfade(_, let outPoint, _): return outPoint
        case .gapless: return nil
        }
    }

    /// Incoming media time the overlap enters at.
    private static func planIncomingOffset(_ plan: TransitionPlan) -> TimeInterval {
        switch plan {
        case .beatMatched(let p): return p.inPoint
        case .crossfade(_, _, let inPoint): return inPoint
        case .gapless: return 0
        }
    }

    /// Remaining seconds at which the trigger must arm: the
    /// overlap itself plus the outgoing tempo ramp's lead, so
    /// the automation's pre-roll starts on time.
    private func planTriggerRemaining(_ planned: PlannedTransition) -> TimeInterval {
        guard let entry = Self.planEntry(planned.plan) else { return 0 }
        let rampLead = TransitionAutomation.tempoRamp(for: planned.plan)?.leadSeconds ?? 0
        return max(duration - entry, 0) + rampLead + 0.5
    }

    /// One-line plan description for the diagnostic journal.
    private static func planDetail(_ planned: PlannedTransition) -> String {
        let base: String
        switch planned.plan {
        case .beatMatched(let p):
            base = String(
                format: "Coda 节拍对齐：入场 %.1f 秒，偏移 %.1f 秒，重叠 %.1f 秒（%d 小节），速率 出×%.3f 入×%.3f，ride %.1f dB，手法 %@",
                p.outPoint, p.inPoint, p.overlapDuration, p.overlapBars,
                p.outgoingRate, p.incomingRate, planned.rideDB,
                planned.style.outroEffect == .echoOut ? "echoOut"
                    : planned.style.outroEffect == .filterSweep ? "filterSweep" : "fade")
        case .crossfade(let fadeDuration, let outPoint, let inPoint):
            base = String(
                format: "Coda 交叉淡化：入场 %.1f 秒，偏移 %.1f 秒，淡化 %.1f 秒，ride %.1f dB",
                outPoint, inPoint, fadeDuration, planned.rideDB)
        case .gapless:
            base = "Coda 无缝切歌（无重叠）"
        }
        // Score/intent annotation: the journal line must
        // say whether the shipped layers ran, so a plan
        // that silently went dark reads as such.
        var extras: [String] = []
        if let score = planned.style.score {
            extras.append("乐谱 \(score.label)")
        } else if let aimDetail = planned.style.aimDetail {
            extras.append("无乐谱（\(aimDetail)）")
        }
        if let intent = planned.style.intent {
            extras.append("意图 \(TransitionIntent.report(intent))")
        }
        return extras.isEmpty ? base : base + "；" + extras.joined(separator: "；")
    }

    /// Headroom the deck home gains reserve for the
    /// loudness boost half (+3 dB max in
    /// `LoudnessCompensation`) and for two decks summing
    /// in an overlap. The master limiter's PreGain makes
    /// the same 3 dB back up (`masterMakeupTargetDB`), so
    /// bodies play at their trimmed level while peaks
    /// stay under the −1 dBFS ceiling.
    private static let loudnessHeadroomDB: Double = 3

    /// Master make-up that pairs with the reserved
    /// headroom: 3 dB while loudness compensation is in
    /// force, 0 otherwise.
    private var masterMakeupTargetDB: Float {
        let settings = AutoMixSettingsStore.shared.values
        return settings.enabled && settings.loudnessCompensationEnabled
            ? Float(Self.loudnessHeadroomDB) : 0
    }

    /// Coda loudness trim as a linear gain, unclamped:
    /// the boost half reaches +3 dB (×1.41) for quiet
    /// masters, peak-guarded inside `trimDB`. Unity when
    /// AutoMix or loudness compensation is off, or when
    /// no analysis is known.
    private func trimGain(for analysis: TrackAnalysis?) -> Float {
        let settings = AutoMixSettingsStore.shared.values
        guard settings.enabled, settings.loudnessCompensationEnabled else { return 1 }
        let config = settings.plannerConfig(outgoingBPM: analysis?.bpm)
        let trim = LoudnessCompensation.trimDB(
            for: analysis, enabled: true,
            config: .targeting(config.loudnessTargetLUFS))
        return Float(pow(10.0, trim / 20.0))
    }

    /// Deck home gain: the trim with the headroom
    /// reserved, so the boost half is audible as a
    /// relative lift (a quiet master sits at unity, a
    /// loud one 6–9 dB under it) and no single deck can
    /// pass unity into the master sum.
    private func homeGain(for analysis: TrackAnalysis?) -> Float {
        let settings = AutoMixSettingsStore.shared.values
        guard settings.enabled, settings.loudnessCompensationEnabled else { return 1 }
        return trimGain(for: analysis)
            * Float(pow(10.0, -Self.loudnessHeadroomDB / 20.0))
    }

    /// The outgoing track's lyric clock from the live lyrics
    /// store, in Coda's `PlanContext` shape. Line ends are
    /// the next line's start (or the line's own duration when
    /// word timing gives one).
    private func outgoingLyricTiming() -> TransitionPlanner.PlanContext.LyricTiming? {
        Self.lyricTiming(from: lyricsStore.lyrics)
    }

    /// Incoming lyric clock for the planner, fetched
    /// with the incoming analysis and raced against a
    /// 10 s ceiling so a slow lyric source never delays
    /// the plan. Failure or timeout plans without the
    /// incoming clock (the previous behavior).
    private func fetchIncomingLyricTiming(
        track: Track
    ) async -> TransitionPlanner.PlanContext.LyricTiming? {
        let song = Song(track: track, neteaseID: nil)
        let lines = await withTaskGroup(of: [LyricLine]?.self) { group in
            group.addTask { [lyricsStore] in
                try? await lyricsStore.fetch(for: song)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return lines.flatMap { Self.lyricTiming(from: $0) }
    }

    private static func lyricTiming(
        from lines: [LyricLine]
    ) -> TransitionPlanner.PlanContext.LyricTiming? {
        guard lines.count >= 2 else { return nil }
        var starts: [TimeInterval] = []
        var ends: [TimeInterval] = []
        for (index, line) in lines.enumerated() {
            starts.append(line.time)
            if let lineDuration = line.duration, lineDuration > 0 {
                ends.append(line.time + lineDuration)
            } else if index + 1 < lines.count {
                ends.append(lines[index + 1].time)
            } else {
                ends.append(line.time + 4)
            }
        }
        return TransitionPlanner.PlanContext.LyricTiming(
            lineStarts: starts, lineEnds: ends)
    }

    /// Builds the Coda plan for one hand-over from the two
    /// analyses, with Cyanic's settings folded in: album
    /// stand-down, energy degradation, fixed mode, the
    /// no-analysis fallback, early-end and quiet-intro
    /// adjustments, and Coda's score vetting.
    private func makePlannedTransition(
        outgoing: TrackAnalysis?, incoming: TrackAnalysis?,
        settings: AutoMixSettingsStore.Values,
        traced: Bool = false
    ) -> PlannedTransition {
        lastPlanBlockerDetail = nil
        lastPlanFallbackDetail = nil
        // Transitions off (Coda's independent switch):
        // smart order and loudness still run, but no seam
        // overlaps — the natural end advances.
        if !settings.transitionsWanted {
            lastPlanFallbackDetail = "自动过渡已关闭：仅智能顺序与响度均衡，本次无缝切歌"
            return PlannedTransition(plan: .gapless, style: .plain, rideDB: 0)
        }
        // Album-sequential playback stands down (Coda's intent
        // stand-down rule, driven by the settings toggle).
        if settings.albumOrderNoTransition, isAlbumSegue() {
            lastPlanFallbackDetail = "专辑顺序播放：保留专辑本身的衔接，无缝切歌"
            return PlannedTransition(plan: .gapless, style: .plain, rideDB: 0)
        }
        if settings.mode == .fixed {
            lastPlanFallbackDetail = "固定淡化模式：不分析，按小节重叠"
            return fixedPlannedTransition(settings: settings)
        }
        // No analysis on either side: Coda's own fallback
        // (its PlayerService.planTransition) — a plain 6 s
        // crossfade on tracks longer than 45 s, gapless
        // otherwise — unless the settings fallback asks for
        // a plain cut. The planner itself returns gapless
        // here; the crossfade is the service layer's answer.
        if outgoing == nil || incoming == nil {
            switch settings.fallback {
            case .normalCut:
                lastPlanFallbackDetail = "分析失败回退「普通切歌」：曲末硬切，无重叠"
                return PlannedTransition(plan: .gapless, style: .plain, rideDB: 0)
            case .fixedCrossfade:
                guard duration > 45 else {
                    lastPlanFallbackDetail = "分析失败回退「固定交叉淡化」：曲长不足 45 秒，无缝切歌"
                    return PlannedTransition(plan: .gapless, style: .plain, rideDB: 0)
                }
                lastPlanFallbackDetail = "分析失败回退「固定交叉淡化」：6 秒固定重叠"
                let fade: TimeInterval = 6
                let early = Double(settings.earlyEndBars)
                    * settings.barSeconds(bpm: nil)
                return PlannedTransition(
                    plan: .crossfade(
                        duration: fade,
                        outPoint: max(duration - fade - early, duration * 0.6),
                        inPoint: 0),
                    style: .plain, rideDB: 0)
            }
        }
        let config = settings.plannerConfig(outgoingBPM: outgoing?.bpm)
        let timing = outgoingLyricTiming()
        let sameAlbum: Bool = {
            guard let current = currentTrack, let next = peekNextTrack(),
                  let key = albumSegueKey(current) else { return false }
            return key == albumSegueKey(next)
        }()
        let context = TransitionPlanner.PlanContext(
            outgoingLyricLineEnds: timing?.lineEnds ?? [],
            outgoingLyricTiming: timing,
            incomingLyricTiming: transitionIncomingLyricTiming,
            sameAlbum: sameAlbum,
            listedAdjacent: isAlbumSegue())
        // The trace ledger costs string building per
        // gate; only the plan-locking call pays it.
        var trace: PlanTrace? = traced ? PlanTrace() : nil
        var planned = TransitionPlanner.plan(
            outgoing: outgoing, incoming: incoming, stems: .none,
            config: config, context: context, trace: &trace)
        // The first gate that cost this pair its
        // beat-match, kept for the plan-lock journal line
        // so a short crossfade reads as a named decision
        // (loudness gap, tempo confidence…) instead of
        // "AutoMix did nothing".
        lastPlanBlockerDetail = trace?.blocker.map {
            "\($0.label)：\($0.detail)"
        }
        // Settings adjustments run *before* the score
        // vetting: early-end pulls the out point earlier,
        // and a score compiled against the pre-adjustment
        // geometry would aim its seam at a point the seam
        // no longer visits. Vetting the adjusted plan
        // keeps the compiler's verdict about the seam
        // that will actually play (audit #7).
        planned = applySettingsAdjustments(planned, settings: settings,
                                           outgoingBPM: outgoing?.bpm)
        // Coda's score vetting (its PlayerService.vettingScore):
        // a score the compiler refuses is stripped, keeping
        // the aim — the blend still runs.
        if let score = planned.style.score {
            let compiled: ScoreCompiler.Compilation? = {
                guard let outgoing, let incoming else { return nil }
                return ScoreCompiler.compile(
                    score, planned: planned, outgoing: outgoing,
                    incoming: incoming, outgoingURL: currentResolvedURL)
            }()
            if compiled?.didCompile != true {
                var style = planned.style
                style.score = nil
                planned = PlannedTransition(
                    plan: planned.plan, style: style, rideDB: planned.rideDB)
                // Only the plan-locking call journals the
                // verdict; the per-tick trigger recompute
                // would repeat it every 100 ms.
                if traced {
                    transitionLog("乐谱审查", detail: (compiled?.refusalReason
                        ?? "乐谱要按两侧的小节网格落点，这次转场手里没有分析。")
                        + "（审查在提前结束 \(settings.earlyEndBars) 小节调整之后）")
                }
            } else if traced, settings.earlyEndBars > 0 {
                transitionLog("乐谱审查", detail: String(
                    format: "乐谱在提前结束 %d 小节调整后编译通过，seam 落点 %.1f 秒与实际出点一致",
                    settings.earlyEndBars, compiled?.seamOutgoing ?? 0))
            }
        }
        if autoMixEnergyConstrained {
            planned = degradeForEnergy(planned)
        }
        return planned
    }

    /// Fixed mode: no analysis, overlap by bars at a nominal
    /// 120 BPM bar, honouring early-end.
    private func fixedPlannedTransition(
        settings: AutoMixSettingsStore.Values
    ) -> PlannedTransition {
        let bar = settings.barSeconds(bpm: nil)
        let overlap = min(Double(settings.transitionBars) * bar, max(duration * 0.4, 1))
        let early = Double(settings.earlyEndBars) * bar
        let outPoint = max(duration - early - overlap, 0)
        guard duration > overlap + 1 else {
            return PlannedTransition(plan: .gapless, style: .plain, rideDB: 0)
        }
        return PlannedTransition(
            plan: .crossfade(duration: overlap, outPoint: outPoint, inPoint: 0),
            style: .plain, rideDB: 0)
    }

    /// Early-end pulls the out point earlier; quiet-intro off
    /// pins the incoming entry to 0. Both preserve the
    /// overlap's shape.
    private func applySettingsAdjustments(
        _ planned: PlannedTransition,
        settings: AutoMixSettingsStore.Values,
        outgoingBPM: Double?
    ) -> PlannedTransition {
        let early = Double(settings.earlyEndBars) * settings.barSeconds(bpm: outgoingBPM)
        switch planned.plan {
        case .beatMatched(let p):
            let outPoint = early > 0 ? max(p.outPoint - early, p.overlapDuration) : p.outPoint
            let inPoint = settings.skipQuietIntro ? p.inPoint : 0
            return PlannedTransition(
                plan: .beatMatched(Self.rebuilt(p, outPoint: outPoint, inPoint: inPoint)),
                style: planned.style, rideDB: planned.rideDB)
        case .crossfade(let fadeDuration, let outPoint, let inPoint):
            let adjustedOut = early > 0 ? max(outPoint - early, fadeDuration) : outPoint
            let adjustedIn = settings.skipQuietIntro ? inPoint : 0
            return PlannedTransition(
                plan: .crossfade(duration: fadeDuration, outPoint: adjustedOut,
                                 inPoint: adjustedIn),
                style: planned.style, rideDB: planned.rideDB)
        case .gapless:
            return planned
        }
    }

    /// Low-power / thermal degradation: the overlap collapses
    /// to a short plain crossfade at the same out point (the
    /// single-deck fade then carries it, as before).
    private func degradeForEnergy(_ planned: PlannedTransition) -> PlannedTransition {
        switch planned.plan {
        case .beatMatched(let p):
            return PlannedTransition(
                plan: .crossfade(duration: 1.2, outPoint: p.outPoint, inPoint: p.inPoint),
                style: .plain, rideDB: 0)
        case .crossfade(_, let outPoint, let inPoint):
            return PlannedTransition(
                plan: .crossfade(duration: 1.2, outPoint: outPoint, inPoint: inPoint),
                style: .plain, rideDB: 0)
        case .gapless:
            return planned
        }
    }

    /// The plan in force for the trigger: recomputed from the
    /// stored analyses so mid-track settings changes and
    /// energy state are honored (the planner is a cheap pure
    /// function).
    private func currentTransitionPlan() -> PlannedTransition {
        makePlannedTransition(
            outgoing: transitionOutgoingAnalysis,
            incoming: transitionIncomingAnalysis,
            settings: AutoMixSettingsStore.shared.values)
    }

    /// Computes the transition plan from both tracks'
    /// analyses once per generation, inside the prepare
    /// window. Incoming analysis needs the prepared stream;
    /// without one the planner falls back per settings.
    private func computeTransitionPlanIfNeeded() {
#if os(iOS)
        let settings = AutoMixSettingsStore.shared.values
        guard settings.enabled, !isFMMode,
              transitionPlanTask == nil,
              let outgoingTrack = currentTrack,
              let incomingTrack = peekNextTrack()?.normalizedForLXPlayback() else { return }
        let generation = resolveGeneration
        let settingsKey = "\(settings.mode.rawValue)|\(settings.loudnessCompensationEnabled)"
            + "|\(settings.transitionBars)|\(settings.earlyEndBars)"
            + "|\(settings.tempoMatch)|\(settings.maxTempoAdjustPercent)"
            + "|\(settings.minConfidencePercent)|\(settings.fallback.rawValue)"
            + "|\(settings.skipQuietIntro)|\(settings.albumOrderNoTransition)"
            + "|\(settings.scoreEnabled)|\(settings.intentEnabled)"
            + "|\(settings.transitionsEnabled)|\(settings.forceBeatMatch)"
            + "|\(settings.disableDominantDeckBlend)|\(settings.disableTwoClockExchange)"
            + "|\(settings.headLatencyPinMS.map { String(format: "%.1f", $0) } ?? "auto")"
        if transitionPlanGeneration == generation,
           transitionPlanSettingsKey != settingsKey
            || transitionPlanIncomingKey != incomingTrack.playbackKey,
           transitionBeganGeneration != generation,
           !engineTransitionScheduled {
            // A planning-relevant setting changed mid-track,
            // or the next track moved (queue edit, Play
            // Next, smart-order commit): drop the locked
            // plan (and any segment rendered for it) and
            // recompute on this same tick. This is the
            // re-arm (Coda `needsReArm`): score / intent /
            // loudness / ride / limiter-regime settings do
            // not move the plan's signature, but they are
            // baked into a rendered segment — clearing it
            // here and re-rendering below keeps the seam
            // from playing the version the toggle just
            // turned off.
            let hadSegment = transitionSegment != nil
            let settingsChanged = transitionPlanSettingsKey != settingsKey
            transitionPlan = nil
            transitionPlanGeneration = -1
            transitionPlanDegraded = false
            transitionPlanIncomingKey = nil
            segmentRenderTask?.cancel()
            segmentRenderTask = nil
            clearTransitionSegment()
            if settingsChanged, hadSegment {
                transitionLog("设置变更重装配",
                              detail: "设置已变更且预渲染片段已武装：旧片段已清除，将按新设置重新规划并重渲染")
            }
        }
        let upgradeDegraded = transitionPlanGeneration == generation
            && transitionPlanDegraded
            && transitionBeganGeneration != generation
            && !engineTransitionScheduled
            && preparedNext?.trackKey == incomingTrack.playbackKey
        guard transitionPlanGeneration != generation || upgradeDegraded else { return }
        if upgradeDegraded {
            // The incoming stream landed after the fallback
            // locked in: replan against it. The old segment
            // (if any) was rendered for the fallback plan.
            transitionPlanDegraded = false
            segmentRenderTask?.cancel()
            segmentRenderTask = nil
            clearTransitionSegment()
        }
        if !settings.analysisWanted {
            // No consumer for an analysis (transitions,
            // order and loudness all off): lock a gapless
            // plan without decoding anything (Coda's
            // `analysisWanted` rule).
            transitionOutgoingAnalysis = nil
            transitionIncomingAnalysis = nil
            transitionIncomingLyricTiming = nil
            let gapless = makePlannedTransition(
                outgoing: nil, incoming: nil, settings: settings, traced: true)
            transitionPlan = gapless
            transitionPlanGeneration = generation
            transitionPlanDegraded = false
            transitionPlanSettingsKey = settingsKey
            transitionPlanIncomingKey = incomingTrack.playbackKey
            incomingDeckHomeGain = homeGain(for: nil)
            updatePrimaryHomeGain(analysis: nil)
            transitionLog("计划就绪", detail: Self.planDetail(gapless))
            if let fallbackDetail = lastPlanFallbackDetail {
                transitionLog("计划回退", detail: fallbackDetail)
            }
            onTransitionPlanReady()
            return
        }
        if settings.mode == .fixed, settings.transitionsWanted {
            // Fixed mode never analyzes (its settings detail
            // promises as much); the resident home gain came
            // from the disk tier at track start.
            transitionOutgoingAnalysis = nil
            transitionIncomingAnalysis = nil
            transitionIncomingLyricTiming = nil
            transitionPlan = fixedPlannedTransition(settings: settings)
            transitionPlanGeneration = generation
            transitionPlanDegraded = false
            transitionPlanSettingsKey = settingsKey
            transitionPlanIncomingKey = incomingTrack.playbackKey
            incomingDeckHomeGain = homeGain(for: nil)
            transitionLog("计划回退", detail: "固定淡化模式：不分析，按小节重叠")
            onTransitionPlanReady()
            // Fixed mode still honors the loudness trim:
            // refresh the resident home gain from the disk
            // tier so a mid-track loudness toggle lands.
            let fixedOutgoingKey = outgoingTrack.playbackKey
            let fixedOutgoingDuration = outgoingTrack.duration
            Task { [weak self] in
                let stored = await CodaAnalysisService.shared.storedAnalysis(
                    trackKey: fixedOutgoingKey,
                    expectedDuration: fixedOutgoingDuration)
                guard let self, generation == self.resolveGeneration else { return }
                self.updatePrimaryHomeGain(analysis: stored)
            }
            return
        }
        let outgoingURL = currentResolvedURL
        transitionPlanTask = Task { [weak self] in
            guard let self else { return }
            async let outgoingAnalysis = Self.transitionAnalysis(
                track: outgoingTrack, url: outgoingURL, settings: settings)
            // The incoming stream usually lands with the
            // pre-resolve that started this same tick; wait
            // for it instead of planning against a nil URL.
            var incomingURL = self.preparedNext?.trackKey == incomingTrack.playbackKey
                ? self.preparedNext?.stream.url : nil
            if incomingURL == nil, let preResolve = self.preResolveTask {
                await preResolve.value
                guard !Task.isCancelled, generation == self.resolveGeneration else { return }
                incomingURL = self.preparedNext?.trackKey == incomingTrack.playbackKey
                    ? self.preparedNext?.stream.url : nil
            }
            async let incomingAnalysis = Self.transitionAnalysis(
                track: incomingTrack, url: incomingURL, settings: settings)
            async let incomingLyricTiming = self.fetchIncomingLyricTiming(
                track: incomingTrack)
            let outgoing = await outgoingAnalysis
            let incoming = await incomingAnalysis
            let incomingTiming = await incomingLyricTiming
            guard !Task.isCancelled, generation == self.resolveGeneration else { return }
            guard self.peekNextTrack()?.normalizedForLXPlayback().playbackKey
                    == incomingTrack.playbackKey else {
                // The next track moved while analyzing
                // (queue edit / smart-order commit): do not
                // lock a plan for a track that is no longer
                // next; the next tick recomputes.
                self.transitionPlanTask = nil
                return
            }
            // A cached file is a landed stream even when the
            // pre-resolve has not produced one: analysis ran
            // against it above, so a nil incoming then means
            // analysis itself failed, not a missing stream.
            let incomingCached = await MusicCacheManager.shared.anyCachedFileURL(
                playbackKey: incomingTrack.playbackKey) != nil
            let remainingNow = max(self.duration - self.livePlaybackTime, 0)
            let readinessDeadline = AutoMixHandoffBudget.readinessDeadline(
                deckBAllowance: max(12, self.lastPrepareDuration))
            if incoming == nil, incomingURL == nil, !incomingCached,
               self.preResolveFailure?.key != incomingTrack.playbackKey,
               remainingNow > readinessDeadline {
                // The incoming stream has not landed yet,
                // but the budget still has room: leave the
                // generation unmarked so the next tick
                // recomputes against preparedNext instead
                // of locking in a no-analysis fallback.
                self.transitionOutgoingAnalysis = outgoing
                self.transitionPlanTask = nil
                // An upgrade attempt that lands here must
                // stay upgradeable: the stream may still
                // arrive later in this generation.
                self.transitionPlanDegraded = true
                self.updatePrimaryHomeGain(analysis: outgoing)
                return
            }
            if incomingURL == nil, !incomingCached {
                // Readiness gate: the incoming direct link
                // is not in hand and the budget's last
                // waiting point has passed (or the resolve
                // already failed). Lock the fallback fade
                // now — with the plan's in-point and curve
                // — instead of cancelling at the arm
                // point; if the stream still lands before
                // the trigger, the degraded-plan upgrade
                // replans against it.
                self.transitionLog(
                    "入场解析未就绪",
                    detail: String(
                        format: "剩余 %.1f 秒时入场直链未落地：计划锁定保底淡化（入场点+曲线），过渡窗口内不再等待解析",
                        remainingNow))
            }
            self.transitionIncomingLyricTiming = incomingTiming
            let planned = self.makePlannedTransition(
                outgoing: outgoing, incoming: incoming, settings: settings,
                traced: true)
            self.transitionOutgoingAnalysis = outgoing
            self.transitionIncomingAnalysis = incoming
            self.transitionPlan = planned
            self.transitionPlanGeneration = generation
            // Degraded only when the incoming side had no
            // stream and no cache at plan time; a later
            // preparedNext landing upgrades it (see the
            // upgrade path at the top of this function).
            self.transitionPlanDegraded = incoming == nil
                && incomingURL == nil && !incomingCached
            self.transitionPlanSettingsKey = settingsKey
            self.transitionPlanIncomingKey = incomingTrack.playbackKey
            self.transitionPlanTask = nil
            self.incomingDeckHomeGain = self.homeGain(for: incoming)
            // The outgoing analysis just landed: apply its
            // loudness trim for the rest of this track.
            self.updatePrimaryHomeGain(analysis: outgoing)
            self.transitionLog("计划就绪", detail: Self.planDetail(planned))
            if let fallbackDetail = self.lastPlanFallbackDetail {
                self.transitionLog("计划回退", detail: fallbackDetail)
            }
            if settings.forceBeatMatch {
                self.transitionLog("调试覆盖",
                                   detail: "forceBeatMatch 已开启：仅推开准入门限，分析缺失时仍如实降级，不编造分析")
            }
            if outgoing == nil || incoming == nil {
                let missing = [
                    outgoing == nil ? "出场曲分析缺失" : nil,
                    incoming == nil ? "入场曲分析缺失" : nil,
                ].compactMap { $0 }.joined(separator: "、")
                let incomingReason = incoming == nil
                    ? (incomingURL == nil && !incomingCached
                        ? "入场直链未落地且无本地缓存"
                        : settings.analyzeOnline
                            ? "分析下载或计算失败（见分析日志）"
                            : "在线分析已关闭且无本地缓存")
                    : ""
                self.transitionLog(
                    "计划降级",
                    detail: "\(missing)\(incomingReason.isEmpty ? "" : "（\(incomingReason)）")，按设置回退计划执行，不编造分析结果。")
            } else if let blocker = self.lastPlanBlockerDetail {
                self.transitionLog("计划门控", detail: "未走节拍对齐：\(blocker)")
            }
            self.onTransitionPlanReady()
            self.maybeRenderTransitionSegment(
                planned: planned, outgoingTrack: outgoingTrack,
                incomingTrack: incomingTrack,
                outgoingAnalysis: outgoing, incomingAnalysis: incoming,
                settings: settings, generation: generation)
        }
#endif
    }

    /// Coda analysis source honoring the analyze-online
    /// setting: cached/downloaded files analyze in place,
    /// streamed tracks stage a download only when allowed.
    private static func transitionAnalysis(
        track: Track, url: URL?,
        settings: AutoMixSettingsStore.Values
    ) async -> TrackAnalysis? {
        var source = url
#if os(iOS)
        if let cached = await MusicCacheManager.shared.anyCachedFileURL(
            playbackKey: track.playbackKey) {
            source = cached
        }
#endif
        return await CodaAnalysisService.shared.analysis(
            trackKey: track.playbackKey, sourceURL: source,
            level: AudioQuality.standard.rawValue,
            source: track.source ?? "wy",
            allowDownload: settings.analyzeOnline,
            expectedDuration: track.duration)
    }

    /// Pre-renders the seam segment when the plan asks for a
    /// score/stem technique (Coda's segment admission rule)
    /// and both tracks have local files. Runs off the main
    /// actor; a late or failed render simply leaves the live
    /// automation to carry the seam.
    private func maybeRenderTransitionSegment(
        planned: PlannedTransition, outgoingTrack: Track, incomingTrack: Track,
        outgoingAnalysis: TrackAnalysis?, incomingAnalysis: TrackAnalysis?,
        settings: AutoMixSettingsStore.Values, generation: Int
    ) {
#if os(iOS)
        guard planned.style.stemTechnique != nil || planned.style.score != nil else { return }
        segmentRenderTask?.cancel()
        let outgoingHome = primaryDeckHomeGain
        let incomingHome = incomingDeckHomeGain
        segmentRenderTask = Task { [weak self] in
            guard let self else { return }
            let outgoingFile = await MusicCacheManager.shared.anyCachedFileURL(
                playbackKey: outgoingTrack.playbackKey)
            let incomingFile = await MusicCacheManager.shared.anyCachedFileURL(
                playbackKey: incomingTrack.playbackKey)
            guard let outgoingFile, let incomingFile,
                  generation == self.resolveGeneration,
                  self.peekNextTrack()?.normalizedForLXPlayback().playbackKey
                    == incomingTrack.playbackKey else { return }
            let config = settings.plannerConfig(outgoingBPM: outgoingAnalysis?.bpm)
            let request = TransitionSegmentRenderer.Request(
                planned: planned,
                outgoingURL: outgoingFile, incomingURL: incomingFile,
                outgoingTrimDB: 20 * log10(Double(max(outgoingHome, 0.001))),
                incomingTrimDB: 20 * log10(Double(max(incomingHome, 0.001))),
                masterLimiterActive: true,
                outgoingAnalysis: outgoingAnalysis,
                incomingAnalysis: incomingAnalysis,
                config: config)
            let rendered = await Task.detached(priority: .utility) {
                try? TransitionSegmentRenderer.render(request, provider: { _ in
                    throw TransitionSegmentRenderer.SegmentError.stemsNotApplied(nil)
                })
            }.value
            guard !Task.isCancelled, generation == self.resolveGeneration,
                  self.peekNextTrack()?.normalizedForLXPlayback().playbackKey
                    == incomingTrack.playbackKey,
                  let rendered else { return }
            self.transitionSegment = rendered
            self.transitionSegmentOutgoingFile = outgoingFile
            self.transitionSegmentIncomingFile = incomingFile
            self.transitionLog("片段预渲染", detail: String(
                format: "预渲染片段就绪，时长 %.1f 秒", rendered.duration))
        }
#endif
    }

    private func transitionLog(_ message: String, detail: String, failed: Bool = false) {
        DiagnosticLogStore.shared.append(
            level: failed ? .error : .info, category: "自动过渡",
            message: message, detail: detail)
    }

    /// Begins the overlap when the playhead enters the
    /// plan's arm window (out point minus the tempo ramp's
    /// lead): the automation's pre-roll bends the outgoing
    /// deck, the incoming deck starts sample-accurately at
    /// the out point, and queue identity advances at the
    /// automation's midpoint.
    private func beginTransitionIfNeeded() {
        guard autoMixEnabled, isPlaying,
              backendHasItem, currentTrack != nil,
              transitionBeganGeneration != resolveGeneration,
              !isFMMode else { return }
        guard peekNextTrack() != nil else { return }
        let planned = currentTransitionPlan()
        guard let entry = Self.planEntry(planned.plan) else {
            // Gapless: the natural end advances.
            transitionBeganGeneration = resolveGeneration
            settleDeckBPreparation()
            recordExecutedSeam(planned: planned, path: "gapless")
            transitionLog("过渡跳过", detail: Self.planDetail(planned))
            return
        }
        let position = livePlaybackTime
        let rampLead = TransitionAutomation.tempoRamp(for: planned.plan)?.leadSeconds ?? 0
        guard position >= entry - rampLead - 0.5 else { return }
        if sleepTimer.consumeEndOfCurrentTrack() {
            sleepStopAtTrackEnd = true
            transitionBeganGeneration = resolveGeneration
            settleDeckBPreparation()
            return
        }
        if autoMixEnergyConstrained {
            startSingleDeckFade(planned: planned)
            return
        }
#if os(iOS)
        if activeBackend == .engine {
            beginEngineDeckTransition(planned: planned)
            return
        }
#endif
        // The AVPlayer chain only remains for tracks whose
        // engine chain failed this session; a plain fade at
        // the plan's out point is the honest degradation
        // there (no second clock to align against).
        startSingleDeckFade(planned: planned)
    }

    /// Single-deck fade-out then advance: the energy-
    /// constrained path and the fallback whenever the
    /// dual-deck overlap cannot run. The fade starts at the
    /// plan's out point and spans the plan's overlap
    /// (clamped), so the incoming track still starts where
    /// Coda's plan put it.
    private func startSingleDeckFade(planned: PlannedTransition) {
        settleDeckBPreparation()
        transitionBeganGeneration = resolveGeneration
        singleDeckFadeGeneration = resolveGeneration
        let generation = resolveGeneration
        let geometry = TransitionAutomation.Geometry(plan: planned.plan)
        let fadeSeconds = autoMixEnergyConstrained
            ? 1.2
            : min(max(geometry.overlapDuration, 0.8), 6)
        // The degraded path keeps the plan's shape: the
        // fade-out follows the settings curve and the
        // incoming track still enters at the plan's
        // in-point, fading in — only the overlap itself
        // is lost, not the entry the planner chose.
        let inPoint = Self.planIncomingOffset(planned.plan)
        let curve = AutoMixSettingsStore.shared.values.fadeCurve
        transitionLog("过渡开始", detail: Self.planDetail(planned))
        fadeVolume(to: 0, duration: fadeSeconds, curve: curve) { [weak self] in
            guard let self, self.isPlaying,
                  generation == self.resolveGeneration,
                  self.endHandledGeneration != generation,
                  self.singleDeckFadeGeneration == generation else { return }
            self.singleDeckFadeGeneration = -1
            self.recordExecutedSeam(planned: planned, path: "singleDeckFade")
            if self.repeatMode == .one, !self.isFMMode {
                self.scrobbleIfNeeded(completed: true)
                self.resetListeningSession()
                if let track = self.currentTrack { self.beginListeningStart(track: track) }
                self.seekFadeInPending = true
                self.seek(to: inPoint)
                self.backendPlay()
                self.isPlaying = true
                self.endHandledGeneration = -1
                self.transitionBeganGeneration = -1
            } else {
                self.advanceToNext(userInitiated: false, startOffset: inPoint)
            }
        }
    }

    // MARK: - Dual-deck engine transition (Coda automation)

    /// Stops any deck-B preparation (load task + secondary
    /// deck) and clears its bookkeeping. The primary deck is
    /// untouched.
    private func settleDeckBPreparation() {
        deckBLoadTask?.cancel()
        deckBLoadTask = nil
        segmentRenderTask?.cancel()
        segmentRenderTask = nil
        clearTransitionSegment()
#if os(iOS)
        enginePlayer?.stopSecondary()
#endif
        deckBPreparedGeneration = -1
        deckBTrackKey = nil
        deckBURL = nil
        deckBOffset = 0
        deckBRequestedQuality = nil
        deckBNotices = []
    }

    /// Pre-decodes the incoming track on the engine's
    /// secondary deck inside the prepare window, held at the
    /// plan's entry offset. Analysis runs in the same window
    /// (computeTransitionPlanIfNeeded), never at the trigger.
    private func prepareDeckBIfNeeded() {
#if os(iOS)
        guard AutoMixSettingsStore.shared.values.transitionsWanted,
              isPlaying, activeBackend == .engine, backendHasItem,
              let enginePlayer, currentTrack != nil, !isFMMode,
              !autoMixEnergyConstrained,
              !engineTransitionScheduled, !engineTransitionAdopted,
              deckBFailedGeneration != resolveGeneration,
              transitionBeganGeneration != resolveGeneration else { return }
        let planned = currentTransitionPlan()
        guard Self.planEntry(planned.plan) != nil else { return }
        let remaining = max(duration - livePlaybackTime, 0)
        let triggerRemaining = planTriggerRemaining(planned)
        guard let incoming = peekNextTrack()?.normalizedForLXPlayback() else { return }
        if deckBLoadTask != nil {
            // A load is in flight: leave it alone unless the
            // queue moved under it, in which case cancel and
            // reload for the new target now.
            guard deckBTrackKey != incoming.playbackKey else { return }
            deckBLoadTask?.cancel()
            deckBLoadTask = nil
            enginePlayer.stopSecondary()
            deckBPreparedGeneration = -1
            deckBTrackKey = nil
            deckBURL = nil
        }
        var offset = Self.planIncomingOffset(planned.plan)
        if let seg = transitionSegment,
           TransitionSegment.Signature(planned: planned) == seg.signature {
            // A signature-matching segment resumes the deck
            // at its tail, so prepare at that offset directly.
            offset = seg.incomingResume
        }
        if deckBPreparedGeneration == resolveGeneration {
            let keyMismatch = deckBTrackKey != incoming.playbackKey
            let offsetMismatch = abs(offset - deckBOffset) > 0.05
            if keyMismatch || (offsetMismatch && remaining > triggerRemaining + 10) {
                deckBLoadTask?.cancel()
                deckBLoadTask = nil
                enginePlayer.stopSecondary()
                deckBPreparedGeneration = -1
                deckBTrackKey = nil
                deckBURL = nil
            } else {
                return
            }
        }
        // Smart mode needs both analyses for the entry offset;
        // wait for them unless the entry is already near.
        if AutoMixSettingsStore.shared.mode == .smart,
           transitionPlanGeneration != resolveGeneration,
           remaining > triggerRemaining + 15 { return }
        // Start the pre-decode late: once ~3 s are held the
        // pump stops pulling, and an AVAssetReader left idle
        // for most of the prepare window risks a CDN
        // idle-timeout killing the connection before the
        // entry. Twenty seconds of lead still covers slow
        // stream starts.
        if remaining > triggerRemaining + 20 { return }
        let url: URL
        let stream: ResolvedStream?
        if repeatMode == .one {
            guard let current = currentResolvedURL else { return }
            url = current
            stream = nil
        } else {
            guard let prepared = preparedNext,
                  prepared.trackKey == incoming.playbackKey,
                  prepared.isFresh else { return }
            url = prepared.stream.url
            stream = prepared.stream
        }
        deckBPreparedGeneration = resolveGeneration
        deckBTrackKey = incoming.playbackKey
        deckBURL = url
        deckBOffset = offset
        // Snapshot the request tier the stream was resolved
        // under, so adoption does not re-derive it from a
        // quality setting changed mid-track.
        let deckBRequest = resolveRequest(
            for: incoming, selectionTier: currentQuality)
        deckBRequestedQuality = deckBRequest.requested
        deckBQualityCapped = deckBRequest.cappedForProcessing
        deckBProviderQuality = stream?.servedQuality ?? servedQualityProviderLabel ?? servedQuality
        deckBProviderLabel = stream?.providerLabel ?? servedQualityProviderLabel
        deckBMeasuredTier = stream?.measuredTier ?? servedQualityMeasuredTier
        deckBSourceLabel = stream?.sourceLabel ?? servedSourceLabel
        deckBServedPlatform = stream?.platform
        deckBNotices = stream?.notices ?? []
        let generation = resolveGeneration
        let rate = playbackRate
        transitionLog("deckB 预备", detail: String(
            format: "下一首《%@》，入场偏移 %.1f 秒，剩余 %.1f 秒",
            incoming.name, offset, remaining))
        deckBLoadTask = Task { [weak self] in
            await enginePlayer.loadSecondary(
                url: url, logLabel: incoming.name, startAt: offset, rate: rate)
            guard let self, generation == self.resolveGeneration else { return }
            self.deckBLoadTask = nil
            if enginePlayer.secondaryIsReady {
                self.transitionLog("deckB 就绪", detail: "《\(incoming.name)》已预解码，等待入场点")
            }
        }
#endif
    }

    /// Arms the Coda automation: schedules the secondary
    /// deck's timed start at the plan's out point and starts
    /// the frame driver. The primary deck keeps playing
    /// untouched; queue identity advances at the midpoint.
    private func beginEngineDeckTransition(planned: PlannedTransition) {
#if os(iOS)
        guard let enginePlayer else {
            startSingleDeckFade(planned: planned)
            return
        }
        guard var entry = Self.planEntry(planned.plan) else { return }
        let position = livePlaybackTime
        let remaining = max(duration - position, 0)
        var armedPlan = planned
        if position >= entry - 0.2 {
            // Entry missed or too close to land: shift the
            // whole plan to the next downbeat so the incoming
            // still enters on the grid, when the overlap fits.
            let geometry = TransitionAutomation.Geometry(plan: planned.plan)
            let nextDownbeat = transitionOutgoingAnalysis?.downbeats.first(
                where: { $0 > position + 0.25 && $0 + geometry.overlapDuration <= duration - 0.5 })
            if let nextDownbeat {
                armedPlan = Self.shiftPlan(planned, outPoint: nextDownbeat)
                entry = nextDownbeat
            } else if remaining > geometry.overlapDuration + 1 {
                let shifted = position + max(0.3, 0.45 * Double(playbackRate))
                armedPlan = Self.shiftPlan(planned, outPoint: shifted)
                entry = shifted
            } else {
                transitionBeganGeneration = resolveGeneration
                settleDeckBPreparation()
                transitionLog("过渡放弃", detail: "入场点已过且剩余不足，自然曲末衔接")
                return
            }
        }
        let incomingKey = peekNextTrack()?.normalizedForLXPlayback().playbackKey
        let deckReady = deckBPreparedGeneration == resolveGeneration
            && deckBTrackKey == incomingKey
            && enginePlayer.secondaryIsReady
        guard deckReady else {
            if position < entry - 0.2 { return }
            transitionBeganGeneration = resolveGeneration
            if preparedNext?.trackKey != incomingKey {
                transitionLog("入场解析未就绪",
                              detail: "武装时刻入场直链不在手：单 deck 保底淡化，入场曲在曲末按前台预算解析")
            }
            if remaining > 2 {
                transitionLog("过渡降级", detail: "deckB 未就绪，单 deck 淡化")
                startSingleDeckFade(planned: armedPlan)
            } else {
                settleDeckBPreparation()
                transitionLog("过渡放弃", detail: "deckB 未就绪且剩余不足，自然曲末衔接")
            }
            return
        }
        // A pre-rendered segment only splices against the
        // exact geometry it was rendered for.
        var segment = transitionSegment
        if let seg = segment,
           TransitionSegment.Signature(planned: armedPlan) != seg.signature {
            segment = nil
            clearTransitionSegment()
            transitionLog("片段预渲染", detail: "片段几何与当前计划不一致，改走实时自动化")
        }
        // The armed plan is recomputed at the trigger; if a
        // late analysis moved the entry offset after deck B
        // pre-decoded, reload while there is time, else align
        // the plan to the offset deck B actually holds. With
        // a segment armed the deck resumes at the segment
        // tail instead — the segment branch below reloads
        // for it, and aligning the plan would detach the
        // plan from the segment's rendered geometry.
        if segment == nil,
           abs(Self.planIncomingOffset(armedPlan.plan) - deckBOffset) > 0.05 {
            if remaining > planTriggerRemaining(armedPlan) + 10 {
                deckBLoadTask?.cancel()
                deckBLoadTask = nil
                enginePlayer.stopSecondary()
                deckBPreparedGeneration = -1
                deckBTrackKey = nil
                deckBURL = nil
                return
            }
            armedPlan = Self.alignIncomingOffset(armedPlan, offset: deckBOffset)
        }
        // Engage the incoming bend before scheduling so the
        // latency compensation reads the right bypass state.
        let bentRate: Float
        if case .beatMatched(let p) = armedPlan.plan {
            bentRate = p.incomingRate
        } else {
            bentRate = 1
        }
        enginePlayer.setSecondaryTempoFactor(bentRate)
        // Segment splice: the incoming deck resumes at the
        // segment's tail, not at the plan's in point. Reload
        // it at `incomingResume` when it was prepared at the
        // plan offset; if there is no time, drop the segment
        // and let the live automation carry the seam.
        var scheduleAt = entry
        var segmentTailWallDelay: TimeInterval = 0
        if let seg = segment {
            if abs(deckBOffset - seg.incomingResume) > 0.05 {
                if position < seg.spliceStart - 3, let deckURL = deckBURL {
                    enginePlayer.stopSecondary()
                    deckBPreparedGeneration = -1
                    deckBOffset = seg.incomingResume
                    let generation = resolveGeneration
                    let rate = playbackRate
                    deckBLoadTask = Task { [weak self] in
                        await enginePlayer.loadSecondary(
                            url: deckURL, logLabel: "segment-resume",
                            startAt: seg.incomingResume, rate: rate)
                        guard let self, generation == self.resolveGeneration else { return }
                        self.deckBLoadTask = nil
                        if enginePlayer.secondaryIsReady {
                            self.deckBPreparedGeneration = generation
                        } else if max(self.duration - self.livePlaybackTime, 0)
                                > self.planTriggerRemaining(armedPlan) + 10 {
                            // The resume reload failed (the
                            // engine already retried once on
                            // a fresh asset): drop the
                            // segment and re-prepare deck B
                            // at the plan offset for the live
                            // automation instead of degrading
                            // the whole generation to a
                            // single-deck fade.
                            self.clearTransitionSegment()
                            self.deckBPreparedGeneration = -1
                            self.deckBFailedGeneration = -1
                            self.deckBTrackKey = nil
                            self.deckBURL = nil
                            self.transitionLog("片段预渲染", detail: "片段尾部重载失败，丢弃片段改走实时自动化")
                            self.prepareDeckBIfNeeded()
                        } else {
                            self.deckBPreparedGeneration = -1
                            self.deckBFailedGeneration = generation
                        }
                    }
                    return
                }
                segment = nil
                clearTransitionSegment()
                transitionLog("片段预渲染", detail: "片段尾部对齐来不及，改走实时自动化")
            } else {
                // The incoming deck starts when the segment
                // reaches its tail window. Segment progress
                // is wall-clock: the buffer starts one seam
                // compensation after the splice point's
                // player-clock instant and plays at rendered
                // speed, so the tail lands at splice +
                // compensation + handoffOutStart in WALL
                // seconds — passed as a wall delay, never
                // folded into a source position (the ramp
                // integral in scheduleSecondary owns the
                // source→wall conversion). The compensation
                // takes the same settings pin the splice
                // head is armed with (EngineAudioPlayer
                // captures it into the driver context):
                // reading the unpinned value here would
                // shift the tail window against the
                // segment whenever a pin is set.
                scheduleAt = seg.spliceStart
                segmentTailWallDelay = SeamLatencyStore.shared
                    .headCompensationSeconds(
                        pin: AutoMixSettingsStore.shared.values.headLatencyPinMS)
                    + seg.handoffOutStart
            }
        }
        let outgoingRamp = TransitionAutomation.tempoRamp(for: armedPlan.plan)
        let primaryBentAtEntry: Bool
        if case .beatMatched(let p) = armedPlan.plan {
            primaryBentAtEntry = abs(p.outgoingRate - 1) > 0.0005
        } else {
            primaryBentAtEntry = false
        }
        guard enginePlayer.scheduleSecondary(
            atPrimaryMediaTime: scheduleAt,
            outgoingRamp: outgoingRamp,
            extraWallDelay: segmentTailWallDelay,
            primaryBentAtEntry: primaryBentAtEntry,
            referenceIsSegment: segment != nil) else { return }
        transitionBeganGeneration = resolveGeneration
        engineTransitionScheduled = true
        engineTransitionPlan = armedPlan
        pendingExecutedSeam = ExecutedSeam(
            planned: armedPlan,
            outgoing: currentTrack,
            incoming: peekNextTrack()?.normalizedForLXPlayback(),
            outgoingAnalysis: transitionOutgoingAnalysis,
            incomingAnalysis: transitionIncomingAnalysis,
            path: segment != nil ? "splicedSegment" : "liveOverlap",
            at: Date())
        let generation = resolveGeneration
        transitionLog("过渡调度", detail: String(
            format: "入场点 %.1f 秒（当前位置 %.1f），下一首《%@》；%@",
            entry, position, peekNextTrack()?.name ?? "-", Self.planDetail(armedPlan)))
        enginePlayer.startAutoMixAutomation(
            planned: armedPlan,
            segment: segment,
            outgoingHomeGain: primaryDeckHomeGain,
            incomingHomeGain: incomingDeckHomeGain,
            fadeCurve: AutoMixSettingsStore.shared.values.fadeCurve,
            seamOutgoingFileURL: transitionSegmentOutgoingFile,
            seamIncomingFileURL: transitionSegmentIncomingFile,
            onMidpoint: { [weak self] in
                guard let self, generation == self.resolveGeneration else { return }
                self.adoptAtMidpoint()
            },
            onComplete: { [weak self] in
                // No resolveGeneration guard here: midpoint
                // adoption already advanced it. finish guards
                // on engineTransitionAdopted, and a cancel
                // disarms the driver before this can fire.
                guard let self else { return }
                self.finishEngineTransition()
            })
#endif
    }

    /// Rebuilds a beat-matched plan at new entry points,
    /// preserving every other field (the plan's points are
    /// immutable in Coda's model).
    private static func rebuilt(_ p: BeatMatchedPlan,
                                outPoint: TimeInterval,
                                inPoint: TimeInterval) -> BeatMatchedPlan {
        var moved = BeatMatchedPlan(
            outPoint: outPoint, inPoint: inPoint, overlapBars: p.overlapBars,
            outgoingRate: p.outgoingRate, incomingRate: p.incomingRate,
            bassSwapOffset: p.bassSwapOffset, overlapDuration: p.overlapDuration)
        moved.rampLeadSeconds = p.rampLeadSeconds
        moved.rampReleaseSeconds = p.rampReleaseSeconds
        moved.rampGlideBackFromSwap = p.rampGlideBackFromSwap
        return moved
    }

    /// Aligns a plan's incoming entry to the offset deck B
    /// was actually loaded at.
    private static func alignIncomingOffset(_ planned: PlannedTransition,
                                            offset: TimeInterval) -> PlannedTransition {
        switch planned.plan {
        case .beatMatched(let p):
            return PlannedTransition(
                plan: .beatMatched(rebuilt(p, outPoint: p.outPoint, inPoint: offset)),
                style: planned.style, rideDB: planned.rideDB)
        case .crossfade(let fadeDuration, let outPoint, _):
            return PlannedTransition(
                plan: .crossfade(duration: fadeDuration, outPoint: outPoint, inPoint: offset),
                style: planned.style, rideDB: planned.rideDB)
        case .gapless:
            return planned
        }
    }

    /// Moves a plan's out point, preserving its shape.
    private static func shiftPlan(_ planned: PlannedTransition,
                                  outPoint: TimeInterval) -> PlannedTransition {
        switch planned.plan {
        case .beatMatched(let p):
            return PlannedTransition(
                plan: .beatMatched(rebuilt(p, outPoint: outPoint, inPoint: p.inPoint)),
                style: planned.style, rideDB: planned.rideDB)
        case .crossfade(let fadeDuration, _, let inPoint):
            return PlannedTransition(
                plan: .crossfade(duration: fadeDuration, outPoint: outPoint, inPoint: inPoint),
                style: planned.style, rideDB: planned.rideDB)
        case .gapless:
            return planned
        }
    }

    /// The automation reached its midpoint — the audible
    /// hand-over: settle the outgoing listening session,
    /// advance queue identity, flip deck roles, and run the
    /// adopted track's bookkeeping (no reload, no seek).
    /// The driver keeps writing both decks by reference, so
    /// the flip does not disturb the overlap's second half.
    private func adoptAtMidpoint() {
#if os(iOS)
        guard engineTransitionScheduled, !engineTransitionAdopted,
              let enginePlayer, let planned = engineTransitionPlan,
              let deckURL = deckBURL else { return }
        guard let peeked = peekNextTrack() else {
            abortEngineAdopt(reason: "队列已无下一首")
            return
        }
        guard peeked.normalizedForLXPlayback().playbackKey == deckBTrackKey else {
            abortEngineAdopt(reason: "队列已变化")
            return
        }
        if repeatMode != .one {
            switch PlaybackQueuePlan.nextDecision(
                orderCount: effectiveOrder.count, currentIndex: currentIndex,
                repeatMode: repeatMode, shuffleEnabled: shuffleEnabled) {
            case .start(let position):
                currentIndex = position
            case .wrap(let reshuffle):
                if reshuffle { effectiveOrder = consumeCycleOrder() }
                currentIndex = 0
            case .none, .endOfQueue:
                abortEngineAdopt(reason: "队列已无下一首")
                return
            }
            if !playNextIndices.isEmpty {
                playNextIndices = PlaybackQueuePlan.prunedBlock(
                    order: effectiveOrder, block: playNextIndices,
                    startedPosition: currentIndex)
            }
        }
        // Settle the outgoing session while the primary deck
        // is still the outgoing track (its duration caps the
        // reported seconds).
        scrobbleIfNeeded(completed: true)
        listeningAnchor = nil
        engineTransitionScheduled = false
        engineTransitionAdopted = true
        enginePlayer.adoptSecondary()
        startPlayingAdopted(
            peeked, deckURL: deckURL,
            incomingStartOffset: Self.planIncomingOffset(planned.plan))
        transitionLog("过渡开始", detail: String(
            format: "Coda 中点交接，下一首《%@》；%@",
            peeked.name, Self.planDetail(planned)))
        // Smart queue order starts its next pick now.
        queueOrderSelector.beginPick()
#endif
    }

    private func abortEngineAdopt(reason: String) {
        engineTransitionScheduled = false
        engineTransitionPlan = nil
#if os(iOS)
        enginePlayer?.cancelAutoMixAutomation()
        enginePlayer?.stopSegment()
        enginePlayer?.resetPrimaryAutoMixChain()
        enginePlayer?.setPrimaryDeckGain(primaryDeckHomeGain)
#endif
        settleDeckBPreparation()
        // Re-arm like settle does: a queue edit inside the
        // scheduling window should not lose the transition
        // for the rest of this track.
        if !sleepStopAtTrackEnd,
           transitionBeganGeneration == resolveGeneration {
            transitionBeganGeneration = -1
        }
        transitionLog("过渡放弃", detail: "\(reason)，自然曲末衔接")
    }

    /// Track-change bookkeeping for a deck-adopted start:
    /// everything `startPlaying` does except stopping the
    /// backend and resolving/loading audio — the adopted
    /// deck is already rendering the incoming track.
    private func startPlayingAdopted(_ track: Track, deckURL: URL,
                                     incomingStartOffset: TimeInterval) {
        resolveTask?.cancel()
        lyricsTask?.cancel()
        trackChangeSliceTask?.cancel()
        trackChangeSliceTask = nil
        transitionPlanTask?.cancel()
        transitionPlanTask = nil
        segmentRenderTask?.cancel()
        segmentRenderTask = nil
        clearTransitionSegment()
        transitionPlan = nil
        transitionPlanGeneration = -1
        transitionPlanDegraded = false
        transitionPlanSettingsKey = nil
        transitionPlanIncomingKey = nil
        // The adopted track's Coda loudness trim becomes the
        // home the settle finish eases to.
        let adoptedHome = homeGain(for: transitionIncomingAnalysis)
        let adoptedAnalysisMissing = transitionIncomingAnalysis == nil
        cachedTailAllowance = transitionIncomingAnalysis.map {
            min(max(track.duration - ($0.outroFadeStart ?? track.duration), 0), 120)
        } ?? 0
        primaryDeckHomeGain = adoptedHome
        primaryTrimGain = trimGain(for: transitionIncomingAnalysis)
#if os(iOS)
        enginePlayer?.primaryHomeGain = adoptedHome
#endif
        transitionOutgoingAnalysis = nil
        transitionIncomingAnalysis = nil
        transitionIncomingLyricTiming = nil
        singleDeckFadeGeneration = -1
        let track = track.normalizedForLXPlayback()
        trackQualityOverride = nil
        currentStartWasAutoAdvance = true
        handoffAwaitingFirstAudio = true
        endWatchdogTask?.cancel()
        endWatchdogTask = nil
        dropPreparedNext()
        preResolveTask?.cancel()
        preResolveTask = nil
        preResolveTargetKey = nil
        activateAudioSession()
        beginHandoffBackgroundTask(reason: "曲末衔接")
        let selectionTier = currentQuality
        let requestedQuality: AudioQuality
        let cappedForProcessing: Bool
        if let deckBRequestedQuality {
            requestedQuality = deckBRequestedQuality
            cappedForProcessing = deckBQualityCapped
        } else {
            let request = resolveRequest(
                for: track, selectionTier: selectionTier)
            requestedQuality = request.requested
            cappedForProcessing = request.cappedForProcessing
        }
        // An adopted start is a successful auto-advance:
        // clear the failure budgets like the resolve path
        // does, so earlier failures do not stop the queue
        // or eat this track's retry.
        consecutiveFailures = 0
        autoAdvanceRetriesUsed = 0
#if os(iOS)
        currentResolvedURL = deckURL
#endif
        currentTrack = track
        recordRecentTrack(track)
#if os(iOS)
        progress = enginePlayer?.currentTime ?? incomingStartOffset
#else
        progress = incomingStartOffset
#endif
        pendingSeek = nil
        isRestoringSeek = false
        duration = track.duration
        persistPosition(progress)
#if os(iOS)
        if isInBackground {
            DiagnosticLogStore.shared.append(
                level: .info, category: "能耗计数",
                message: "后台切歌能耗计数（上一曲区间）",
                detail: EnergyDiagnostics.shared.snapshotAndReset())
        }
#endif
        lyricSeekTarget = nil
        lyricsRequestID = UUID()
        queuedSeekTarget = nil
        let staleSeekCompletions = queuedSeekCompletions
        queuedSeekCompletions = []
        staleSeekCompletions.forEach { $0() }
        seekGeneration &+= 1
        seekRetryCount = 0
        seekInFlight = false
        isScrubbing = false
        qualitySelectionTier = selectionTier
        requestedQualityTier = requestedQuality
        qualityCappedForProcessing = cappedForProcessing
        clearServedQuality(for: track)
        unblockSource = nil
        isTrial = false
        highlightedLyricID = nil
        lastSystemLyricText = nil
        resolvedNeteaseLyricID = nil
        resetListeningSession()
        isPlaying = true
        lyricSeekRevision &+= 1
#if os(iOS)
        NowPlayingManager.shared.updateCurrentLyric(nil)
        lyricsLiveActivityController.stop()
        lyricsNotificationController.stop()
#endif
        resolveGeneration += 1
        let generation = resolveGeneration
#if os(iOS)
        // No incoming analysis rode the adoption (fixed
        // mode before its plan landed): pull the resident
        // gain from the disk tier instead of unity.
        if adoptedAnalysisMissing {
            applyCachedResidentGain(track: track)
        }
#endif
        isBuffering = false
#if os(iOS)
        enginePlaybackEnded = false
        LXUserAPIService.shared.prioritizeForeground(trackKey: track.playbackKey)
#endif
        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        persistState()
        for notice in deckBNotices {
            FeedbackCenter.shared.show(notice, kind: .info)
        }
#if os(iOS)
        let interimDisplay = deckBMeasuredTier != nil
            ? deckBProviderQuality
            : verifiedServedQuality(providerQuality: deckBProviderQuality, audioTrack: nil)
        if deckBProviderQuality?.lowercased() == "preview" {
            isTrial = true
            FeedbackCenter.shared.show(
                String(localized: "未找到完整音源，当前为 30 秒试听片段"), kind: .info)
        }
        publishServedQuality(
            displayRaw: interimDisplay,
            providerLabel: deckBProviderLabel ?? deckBProviderQuality,
            measuredTier: deckBMeasuredTier,
            basis: deckBMeasuredTier != nil
                ? "解析时文件头实测"
                : (Self.canonicalQualityType(interimDisplay) == nil && deckBProviderQuality != nil
                    ? "音源返回语义档位或不明标签，待文件实测确认，先显示检测中"
                    : "音源返回标签（待文件实测）"),
            for: track)
        servedSourceLabel = deckBSourceLabel
        if !deckURL.isFileURL, deckBProviderQuality?.lowercased() != "preview" {
            let cacheTrack = track
            let cacheURL = deckURL
            let cacheRequestedQuality = requestedQuality
            let cacheServedQuality = deckBProviderQuality
            let cacheProviderLabel = deckBProviderLabel
            let cacheSourceLabel = deckBSourceLabel
            let cachePlatform = deckBServedPlatform
            Task(priority: .utility) { [weak self] in
                try? await Task.sleep(for: TrackChangeSlice.musicCache)
                guard !Task.isCancelled, let self,
                      generation == self.resolveGeneration else { return }
                await MusicCacheManager.shared.cacheStream(
                    track: cacheTrack,
                    requestedQuality: cacheRequestedQuality,
                    streamURL: cacheURL,
                    servedQuality: cacheServedQuality,
                    providerLabel: cacheProviderLabel,
                    sourceLabel: cacheSourceLabel,
                    platform: cachePlatform)
            }
        }
        probeAdoptedTrack(track: track, url: deckURL, generation: generation,
                          requestedQuality: requestedQuality)
#endif
#if os(iOS)
        startEngineTicker(generation: generation)
        observeEngineFailure(track: track, url: deckURL, generation: generation,
                             startPosition: progress)
#endif
        beginListeningStart(track: track)
#if os(iOS)
        scheduleTrackChangePreResolves(generation: generation)
#endif
        lyricsTask = Task { [weak self] in
            guard let self else { return }
            await self.loadLyrics(for: track, generation: generation)
            for delay in [2_500_000_000, 6_000_000_000] as [UInt64] {
                guard !Task.isCancelled, generation == self.resolveGeneration,
                      self.lyricsStore.lyrics.isEmpty,
                      self.lyricsStore.plainText == nil else { return }
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, generation == self.resolveGeneration else { return }
                await self.loadLyrics(for: track, generation: generation)
            }
        }
        // No natural end preceded this start; do not let the
        // handoff log measure a gap from an older track end.
        lastTrackEndedAt = nil
        handoffFirstAudioReached()
    }

    /// Quality probe for a deck-adopted start: the same
    /// measurement the resolve path runs, against the asset
    /// the adopted deck is already decoding.
    private func probeAdoptedTrack(track: Track, url: URL, generation: Int,
                                   requestedQuality: AudioQuality) {
#if os(iOS)
        let providerQualitySnapshot = deckBProviderLabel ?? deckBProviderQuality
        let resolveMeasuredSnapshot = deckBMeasuredTier
        let sourceLabelSnapshot = deckBSourceLabel
        let servedPlatformSnapshot = deckBServedPlatform
        let urlHost = url.host ?? "-"
        let urlExtension = url.pathExtension.isEmpty ? "-" : url.pathExtension.lowercased()
        let asset = enginePlayer?.primaryAsset
        Task { [weak self] in
            guard let self else { return }
            let probed: AVAssetTrack?
            if let asset {
                probed = await self.loadAudioTrack(from: asset, timeout: 6)
            } else {
                probed = nil
            }
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            let measured = await Self.measuredQuality(
                claimed: providerQualitySnapshot, track: probed)
            let fileTier: String?
            let fileUnreachable: Bool
            if measured == nil {
                switch await RemoteAudioInspector.measure(of: url, duration: track.duration) {
                case .tier(let tier):
                    fileTier = tier
                    fileUnreachable = false
                case .unreachable:
                    fileTier = nil
                    fileUnreachable = true
                case .inconclusive:
                    fileTier = resolveMeasuredSnapshot
                    fileUnreachable = false
                }
            } else {
                fileTier = nil
                fileUnreachable = false
            }
            let providerUnknown = providerQualitySnapshot == nil
                || AudioQuality.isUnknownResolvedQuality(providerQualitySnapshot ?? "")
            let urlTier = providerUnknown ? Self.tierFromURL(url) : nil
            let shown = measured ?? fileTier ?? urlTier ?? providerQualitySnapshot
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            let shownBasis: String = {
                if measured != nil { return "音频轨道实测" }
                if fileTier != nil { return "文件头实测" }
                if fileUnreachable { return "文件头实测确认地址不可达（显示沿用地址推断/音源标签）" }
                if urlTier != nil { return "地址文件名推断（音源未返回标签）" }
                if providerQualitySnapshot != nil { return "音源返回标签（文件未测出码率，不按 128k 处理）" }
                return "无可用证据"
            }()
            self.publishServedQuality(
                displayRaw: shown,
                providerLabel: providerQualitySnapshot,
                measuredTier: measured ?? fileTier,
                basis: shownBasis,
                for: track)
            let canonicalShown = Self.canonicalQualityType(shown)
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
                let rateLine = $0.bitrate > 0 ? "\(Int($0.bitrate / 1000)) kbps" : "码率未读到"
                return "\(fourCC($0.format)) · \(Int($0.sampleRate)) Hz · \($0.bits > 0 ? "\($0.bits) bit · " : "")\($0.channels) 声道 · \(rateLine)"
            } ?? "无法读取（沿用音源标签）"
            let requestedLabel = requestedQuality.platformLabel(track.source)
            let usedLabel = canonicalShown.flatMap(AudioQuality.init(lxType:))?.platformLabel(track.source) ?? "未知"
            let wasDowngraded: Bool = {
                guard let wantedRank = Self.qualityRank(requestedQuality.lxType),
                      let gotRank = Self.qualityRank(canonicalShown) else { return false }
                return gotRank > wantedRank
            }()
            let selectionTierSnapshot = self.qualitySelectionTier ?? requestedQuality
            let cappedDowngrade: Bool = {
                guard self.qualityCappedForProcessing,
                      let selectionRank = Self.qualityRank(selectionTierSnapshot.lxType),
                      let gotRank = Self.qualityRank(canonicalShown) else { return false }
                return gotRank > selectionRank
            }()
            let audioSeconds: TimeInterval
            if let asset {
                audioSeconds = (try? await asset.load(.duration))?.seconds ?? 0
            } else {
                audioSeconds = 0
            }
            let audioLengthLine: String = {
                guard audioSeconds.isFinite, audioSeconds > 0 else { return "时长：音频未读到" }
                let catalogue = track.duration
                let gap = catalogue > 0 ? audioSeconds - catalogue : 0
                let note = abs(gap) > 2.5 ? "（相差 \(String(format: "%+.1f", gap)) 秒：可能是另一个版本，歌词可能对不上）" : ""
                return String(format: "时长：音频 %.1f 秒 / 歌曲信息 %.1f 秒", audioSeconds, catalogue) + note
            }()
            let ownPlatform = (track.source ?? track.sourceMetadata["source"] ?? "wy").lowercased()
            if providerQualitySnapshot?.lowercased() != "preview",
               audioSeconds.isFinite, audioSeconds > 0, audioSeconds <= 35,
               track.duration >= 60,
               (self.previewRejects[track.playbackKey]?.count ?? 0) < 3 {
                self.previewRejects[track.playbackKey, default: []].insert(url.absoluteString)
                if url.isFileURL {
                    Task { await MusicCacheManager.shared.removeEntry(forFileURL: url) }
                }
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "播放音源",
                    message: "检测到试听片段，准备换源",
                    detail: [
                        "歌曲：\(track.name) · \(track.artistNames)",
                        String(format: "音频实际时长：%.1f 秒", audioSeconds),
                        "曲库时长：\(Int(track.duration)) 秒",
                        "来源：\(sourceLabelSnapshot ?? "-")",
                        "地址：\(urlHost) · .\(urlExtension)",
                    ].joined(separator: "\n"))
                FeedbackCenter.shared.show("音源返回的是试听片段，正在换源重试", kind: .info)
                self.startPlaying(track, indexUnchanged: true, resumeAt: nil,
                                  preserveTrackQualityOverride: true,
                                  autoAdvance: self.currentStartWasAutoAdvance)
                return
            }
            if let served = servedPlatformSnapshot, served != ownPlatform,
               audioSeconds.isFinite, audioSeconds > 0,
               abs(audioSeconds - track.duration) > 0.25 {
                Task { [weak self] in
                    await self?.realignLyrics(for: track, servedPlatform: served,
                                              generation: generation)
                }
            }
            let platformNote: String = {
                guard let served = servedPlatformSnapshot, served != ownPlatform else { return "" }
                return "（这首歌在\(ownPlatform)没有该音质，音频取自 \(served) 平台的同一首歌）"
            }()
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            DiagnosticLogStore.shared.append(
                level: (wasDowngraded || cappedDowngrade) ? .warning : .info,
                category: "播放音质",
                message: "\(track.name) → \(usedLabel)\(wasDowngraded ? "（已降级）" : (cappedDowngrade ? "（兼容模式封顶）" : ""))",
                detail: [
                    "歌曲：\(track.name) · \(track.artistNames)",
                    "平台：\(track.source ?? "wy")　来源：\(sourceLabelSnapshot ?? "-")" + platformNote,
                    "播放模式：\(SettingsManager.shared.playbackSourceMode.rawValue)",
                    "所选音质：\(selectionTierSnapshot.displayName)（\(selectionTierSnapshot.lxType)）",
                    "请求档：\(requestedLabel)（\(requestedQuality.lxType)）\(self.qualityCappedForProcessing ? "（兼容模式封顶）" : "")",
                    "解析档（音源返回标签）：\(providerQualitySnapshot ?? "无")",
                    "实测档：\(self.servedQualityMeasuredTier ?? "未测出")",
                    "文件实测：\(factsLine)",
                    "播放链：engine（双 deck 过渡采纳）",
                    "文件头实测：\(fileTier ?? "无")",
                    "判定依据：\(shownBasis)",
                    "显示档（实际使用）：\(usedLabel)\(canonicalShown.map { "（\($0)）" } ?? "")",
                    "地址：\(urlHost) · .\(urlExtension)",
                    "解析耗时：预解析（双 deck 采纳，无重新解析）",
                    audioLengthLine,
                ].joined(separator: "\n"))
            let qualityNoticeEnabled = UserDefaults.standard.object(
                forKey: "moumusic.qualityDowngradeNotice") as? Bool ?? true
            if wasDowngraded, qualityNoticeEnabled {
                FeedbackCenter.shared.show(
                    "这首歌没有「\(requestedQuality.displayName)」音源（需歌曲本身提供且账号有对应会员），已按 \(usedLabel) 播放",
                    kind: .info)
            }
            if generation == self.resolveGeneration {
                self.reconcileProcessingBackend()
            }
        }
#endif
    }

    /// Ramp completed (or the outgoing deck ended first):
    /// stop the old deck, ease the adopted deck to its home
    /// gain, and bend its tempo back to unity.
    /// The overlap completed: stop the outgoing deck, walk
    /// the surviving deck's rate and ride home through
    /// Coda's settle frames, and clear the seam state.
    private func finishEngineTransition() {
#if os(iOS)
        // A finish reached off the segment-complete path
        // (secondary ended early) must not leave the
        // segment buffer playing over the settle.
        enginePlayer?.stopSegment()
#endif
        guard engineTransitionAdopted else { return }
        engineTransitionAdopted = false
        if let pendingExecutedSeam {
            lastExecutedSeam = pendingExecutedSeam
            self.pendingExecutedSeam = nil
        }
        let planned = engineTransitionPlan
        engineTransitionPlan = nil
        deckBPreparedGeneration = -1
        deckBTrackKey = nil
        deckBURL = nil
        deckBOffset = 0
        deckBRequestedQuality = nil
        deckBNotices = []
        segmentRenderTask?.cancel()
        segmentRenderTask = nil
        clearTransitionSegment()
#if os(iOS)
        if let planned {
            // Settle first (it owns the primary's rate/gain
            // until it lands), then stop the outgoing deck
            // once its echo tail has rung out.
            let home = primaryDeckHomeGain
            enginePlayer?.startAutoMixSettle(planned: planned, homeGain: home) { [weak self] in
                guard let self else { return }
                self.enginePlayer?.stopSecondary()
                self.enginePlayer?.resetPrimaryAutoMixChain()
                if self.isPlaying {
                    self.easePrimaryDeckGainHome()
                } else {
                    self.enginePlayer?.setPrimaryDeckGain(self.primaryDeckHomeGain)
                }
            }
        } else {
            enginePlayer?.stopSecondary()
            enginePlayer?.resetPrimaryAutoMixChain()
            if isPlaying {
                easePrimaryDeckGainHome()
            } else {
                enginePlayer?.setPrimaryDeckGain(primaryDeckHomeGain)
            }
        }
#endif
        transitionLog("过渡结束", detail: "Coda 重叠完成，旧 deck 已停，速率与增益回主场")
    }

    /// Coda loudness home gain: the primary deck's resting
    /// gain is the current track's trim while AutoMix is on,
    /// unity otherwise. Updates ease the deck when audible
    /// and not mid-transition.
    private func updatePrimaryHomeGain(analysis: TrackAnalysis?) {
        let home = homeGain(for: analysis)
        primaryDeckHomeGain = home
        primaryTrimGain = trimGain(for: analysis)
#if os(iOS)
        enginePlayer?.primaryHomeGain = home
        if activeBackend == .engine {
            // An adopted overlap owns the deck gains until
            // its settle lands this home; every other state
            // lands the home now (paused decks set directly
            // so resume starts at the right level). The
            // master make-up moves with the home so the
            // reserved headroom never reads as a level dip.
            if !engineTransitionAdopted {
                if isPlaying, !engineTransitionScheduled {
                    easePrimaryDeckGainHome()
                } else if !isPlaying {
                    enginePlayer?.setPrimaryDeckGain(home)
                    enginePlayer?.setMasterMakeupDB(masterMakeupTargetDB)
                }
            }
        } else if !transitionOwnsGain {
            // AVPlayer chain: the trim rides the chain gain.
            if isPlaying {
                fadeVolume(to: chainRestingGain, duration: 0.3)
            } else {
                backendGain = chainRestingGain
            }
        }
#endif
    }

    /// Track-start home gain from the stored analysis tier
    /// only (no decode at start); a miss leaves unity until
    /// the prepare-window analysis lands.
    private func applyCachedResidentGain(track: Track) {
#if os(iOS)
        guard autoMixEnabled else { return }
        let generation = resolveGeneration
        Task { [weak self] in
            guard let self else { return }
            let cached = await CodaAnalysisService.shared.storedAnalysis(
                trackKey: track.playbackKey, expectedDuration: track.duration)
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey,
                  let cached else { return }
            self.cachedTailAllowance = min(
                max(track.duration - (cached.outroFadeStart ?? track.duration), 0), 120)
            self.updatePrimaryHomeGain(analysis: cached)
        }
#endif
    }

    /// Album-order segue detection: sequential queue
    /// order (no shuffle, no Play Next insertion at the
    /// landing slot) with the incoming track continuing
    /// the same album — by album play source, or by
    /// matching album identity with adjacent track
    /// numbers.
    private func isAlbumSegue() -> Bool {
        guard !shuffleEnabled, !isFMMode, repeatMode != .one,
              let outgoing = currentTrack,
              let incoming = peekNextTrack() else { return false }
        let landingPosition = currentIndex + 1 < effectiveOrder.count
            ? currentIndex + 1 : 0
        guard effectiveOrder.indices.contains(landingPosition) else { return false }
        // playNextIndices holds queue indices, not order
        // positions.
        if playNextIndices.contains(effectiveOrder[landingPosition]) { return false }
        if case .album = source {
            return trackNumbersAdjacent(outgoing: outgoing, incoming: incoming)
        }
        guard albumSegueKey(outgoing) != nil,
              albumSegueKey(outgoing) == albumSegueKey(incoming) else { return false }
        return trackNumbersAdjacent(outgoing: outgoing, incoming: incoming)
    }

    private func albumSegueKey(_ track: Track) -> String? {
        let sourceKey = (track.source ?? track.sourceMetadata["source"] ?? "wy")
            .lowercased()
        if track.album.id > 0 { return "\(sourceKey)|id\(track.album.id)" }
        if let mid = track.sourceMetadata["albumMid"] ?? track.sourceMetadata["albumId"],
           !mid.isEmpty {
            return "\(sourceKey)|mid\(mid)"
        }
        let name = track.album.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !name.isEmpty else { return nil }
        return "\(sourceKey)|name\(name)|\(track.artistNames.lowercased())"
    }

    private func trackNumbersAdjacent(outgoing: Track, incoming: Track) -> Bool {
        guard outgoing.trackNo > 0, incoming.trackNo > 0 else {
            // No track numbers: only the album play source
            // (handled by the caller branch) proves order.
            if case .album = source { return true }
            return false
        }
        let sameDisc = (outgoing.disc ?? "") == (incoming.disc ?? "")
        if sameDisc { return incoming.trackNo == outgoing.trackNo + 1 }
        // Disc change: first track of a later disc.
        return incoming.trackNo == 1 && outgoing.trackNo > 1
    }

    private func easePrimaryDeckGainHome() {
#if os(iOS)
        engineGainTask?.cancel()
        guard let enginePlayer else { return }
        let start = enginePlayer.primaryDeckGain
        let target = primaryDeckHomeGain
        // The master make-up eases on the same clock as
        // the deck home: reserving headroom on the deck
        // while making it up at the master is one level
        // move, not two.
        let makeupStart = enginePlayer.masterMakeupDB
        let makeupTarget = masterMakeupTargetDB
        guard abs(start - target) > 0.01
                || abs(makeupStart - makeupTarget) > 0.01 else {
            enginePlayer.setPrimaryDeckGain(target)
            enginePlayer.setMasterMakeupDB(makeupTarget)
            return
        }
        engineGainTask = Task { @MainActor [weak self] in
            let steps = 16
            for step in 1...steps {
                try? await Task.sleep(
                    nanoseconds: UInt64(0.8 / Double(steps) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                let fraction = Float(step) / Float(steps)
                self.enginePlayer?.setPrimaryDeckGain(
                    start + (target - start) * fraction)
                self.enginePlayer?.setMasterMakeupDB(
                    makeupStart + (makeupTarget - makeupStart) * fraction)
            }
            self?.engineGainTask = nil
        }
#endif
    }

    /// Settles any dual-deck transition state (pause, seek,
    /// manual skip, chain switch, AutoMix off): before the
    /// midpoint the outgoing track simply continues; after
    /// it the incoming track continues at home gain.
    private func settleEngineTransition(cancelled: Bool) {
#if os(iOS)
        enginePlayer?.stopSegment()
#endif
        let wasAdopted = engineTransitionAdopted
        let wasScheduled = engineTransitionScheduled
        let wasPrepared = deckBPreparedGeneration == resolveGeneration
            || deckBLoadTask != nil
        guard wasAdopted || wasScheduled || wasPrepared
                || engineGainTask != nil
                || enginePlayer?.autoMixAutomationActive == true else { return }
        engineGainTask?.cancel()
        engineGainTask = nil
        let planned = engineTransitionPlan
        engineTransitionAdopted = false
        engineTransitionScheduled = false
        engineTransitionPlan = nil
        // Mid-overlap cancel while audible settles the bend
        // and ride home; the outgoing deck must survive
        // until the settle lands or its echo tail is cut
        // with it, so its teardown waits for the settle.
        let echoSettle = wasAdopted && isPlaying && planned != nil
        if echoSettle {
            deckBLoadTask?.cancel()
            deckBLoadTask = nil
            segmentRenderTask?.cancel()
            segmentRenderTask = nil
            clearTransitionSegment()
            deckBPreparedGeneration = -1
            deckBTrackKey = nil
            deckBURL = nil
            deckBOffset = 0
            deckBRequestedQuality = nil
            deckBNotices = []
        } else {
            settleDeckBPreparation()
        }
#if os(iOS)
        enginePlayer?.cancelAutoMixAutomation()
        enginePlayer?.stopSegment()
        if echoSettle, let planned {
            // The chain reset waits for the settle to land:
            // resetting first would snap the primary's bend
            // to unity for one tick before the settle's
            // first frame pulls it back onto the glide.
            let home = primaryDeckHomeGain
            enginePlayer?.startAutoMixSettle(planned: planned, homeGain: home) { [weak self] in
                guard let self else { return }
                self.enginePlayer?.stopSecondary()
                self.enginePlayer?.resetPrimaryAutoMixChain()
                self.easePrimaryDeckGainHome()
            }
        } else {
            enginePlayer?.resetPrimaryAutoMixChain()
            enginePlayer?.setPrimaryDeckGain(primaryDeckHomeGain)
        }
#endif
        if !wasAdopted, !sleepStopAtTrackEnd,
           transitionBeganGeneration == resolveGeneration {
            transitionBeganGeneration = -1
        }
        if cancelled {
            transitionLog("过渡取消", detail: wasAdopted
                ? "重叠中取消，落到入场曲全音量"
                : "入场前取消，出场曲继续")
        }
    }

    /// Secondary-deck failure: after the midpoint it is the
    /// outgoing deck dying mid-overlap (finish the
    /// transition); before it the deck-B load failed (mark
    /// this generation so preparation does not loop, degrade).
    private func handleSecondaryDeckFailure(reason: String) {
        transitionLog("deckB 失败", detail: reason, failed: true)
        if engineTransitionAdopted {
            finishEngineTransition()
            return
        }
        let planned = engineTransitionPlan
        let wasScheduled = engineTransitionScheduled
        engineTransitionScheduled = false
        engineTransitionPlan = nil
#if os(iOS)
        enginePlayer?.cancelAutoMixAutomation()
        enginePlayer?.stopSegment()
        enginePlayer?.resetPrimaryAutoMixChain()
        enginePlayer?.setPrimaryDeckGain(primaryDeckHomeGain)
#endif
        // A graph rebuild is not a deck failure: leave the
        // generation unmarked so preparation re-runs and the
        // transition can still arm after the rebuild.
        if !reason.hasPrefix("引擎重建") {
            // A preparation-phase decode failure with time
            // still on the clock is most often a stale
            // signed direct link (LX and NetEase CDN URLs
            // both expire): re-resolve once and prepare
            // again instead of degrading the generation.
            // The segment (rendered from cache files) is
            // kept; only the deck preparation resets.
            let remainingNow = max(duration - livePlaybackTime, 0)
            if !wasScheduled,
               deckBReResolvedGeneration != resolveGeneration,
               remainingNow > planTriggerRemaining(currentTransitionPlan()) + 15 {
                deckBReResolvedGeneration = resolveGeneration
                transitionLog("deckB 重解析", detail: "入场预备失败（\(reason)），直链可能已过期，重新解析后重试预备")
                deckBLoadTask?.cancel()
                deckBLoadTask = nil
#if os(iOS)
                enginePlayer?.stopSecondary()
#endif
                deckBPreparedGeneration = -1
                deckBTrackKey = nil
                deckBURL = nil
                dropPreparedNext()
                schedulePreResolveIfNeeded(remaining: remainingNow)
                return
            }
            deckBFailedGeneration = resolveGeneration
        }
        settleDeckBPreparation()
        if wasScheduled, isPlaying, let planned {
            transitionBeganGeneration = resolveGeneration
            let remaining = max(duration - livePlaybackTime, 0)
            if remaining > 2 {
                startSingleDeckFade(planned: planned)
            }
        }
    }

    /// Cancels any in-flight overlap and settles on the
    /// audible track: before the midpoint the outgoing track
    /// continues at home gain; after it the incoming track
    /// does. Called on pause, seek, manual skips and when
    /// AutoMix is switched off.
    private func cancelTransition() {
        if singleDeckFadeGeneration == resolveGeneration {
            singleDeckFadeGeneration = -1
            fadeTask?.cancel()
            if isPlaying { backendGain = chainRestingGain }
        }
        settleEngineTransition(cancelled: true)
    }

    // MARK: - Smart queue order (Coda QueueOrderSelector)

    /// Coda's queue-order selector, fed by Cyanic's analysis
    /// service at scoring quality. One pick per track: the
    /// escalation runs inside the prepare window and the
    /// winner is moved to the next slot before deck-B
    /// preparation locks onto it.
#if os(iOS)
    @ObservationIgnored private lazy var queueOrderSelector: QueueOrderSelector = {
        let selector = QueueOrderSelector()
        selector.scoringAnalysisProvider = { [weak self] track in
            guard let self else { return nil }
            let settings = AutoMixSettingsStore.shared.values
            guard settings.analyzeOnline else {
                return await CodaAnalysisService.shared.storedAnalysis(
                    trackKey: track.playbackKey, expectedDuration: track.duration)
            }
            guard let resolved = await self.resolveScoringStream(for: track) else {
                return nil
            }
            return await CodaAnalysisService.shared.analysis(
                trackKey: track.playbackKey, sourceURL: resolved,
                level: QueueOrderSelector.scoringLevel,
                source: track.source ?? "wy", allowDownload: true,
                expectedDuration: track.duration)
        }
        selector.onCandidateReady = { [weak self] in
            self?.updateQueueOrderPick()
        }
        return selector
    }()
#endif

    /// Bounded cache prefill (Coda `QueuePrefetcher`):
    /// while the network is free, the next few songs'
    /// bytes land in `MusicCacheManager` ahead of time,
    /// so segment pre-rendering finds both files local
    /// and analysis reuses the same bytes. Resolution
    /// rides the ordinary `resolveStream` path (the
    /// pre-resolve shares its cache), and the fill
    /// merges by cache key with play-driven downloads.
#if os(iOS)
    @ObservationIgnored private lazy var queuePrefetcher: QueuePrefetcher = {
        QueuePrefetcher(
            resolver: { [weak self] track in
                guard let self else { return nil }
                let normalized = track.normalizedForLXPlayback()
                let (requested, _) = self.resolveRequest(
                    for: normalized,
                    selectionTier: SettingsManager.shared.effectiveAudioQuality)
                let resolution = await self.resolveStream(
                    for: normalized, requestedQuality: requested,
                    announce: false, isStillValid: { true })
                guard case .resolved(let stream) = resolution else { return nil }
                // A trial fragment must never fill the
                // cache as if it were the whole song.
                if stream.servedQuality?.lowercased() == "preview" { return nil }
                return QueuePrefetcher.PrefetchSource(
                    url: stream.url, servedQuality: stream.servedQuality,
                    providerLabel: stream.providerLabel,
                    sourceLabel: stream.sourceLabel, platform: stream.platform)
            },
            qualityFor: { [weak self] track in
                guard let self else { return .standard }
                let (requested, _) = self.resolveRequest(
                    for: track.normalizedForLXPlayback(),
                    selectionTier: SettingsManager.shared.effectiveAudioQuality)
                return requested
            },
            isDownloaded: { track in
                DownloadManager.shared.record(for: track) != nil
            },
            onStored: { [weak self] track, file in
                // The words ride along: a prefetched track
                // gets its `.lrc` sidecar now, so the
                // score compiler's offline paths can read
                // them when this track's seam compiles.
                guard let self, !LyricsSidecar.exists(for: file) else { return }
                let song = Song(track: track.normalizedForLXPlayback(), neteaseID: nil)
                if let lines = try? await self.lyricsStore.fetch(for: song) {
                    LyricsSidecar.write(lines: lines, for: file)
                }
            })
    }()

    /// Offers the prefetcher its current window. Cheap
    /// to call every tick: an identical request is a
    /// no-op inside the prefetcher.
    private func updateQueuePrefetch() {
        guard autoMixEnabled, isPlaying, !isFMMode,
              let current = currentTrack else {
            queuePrefetcher.update(nil, tracks: [])
            return
        }
        let upcoming = peekUpcomingTracks(limit: 8)
            .map { $0.normalizedForLXPlayback() }
        guard !upcoming.isEmpty else {
            queuePrefetcher.update(nil, tracks: [])
            return
        }
        queuePrefetcher.update(
            QueuePrefetchRequest(
                currentKey: current.playbackKey,
                upcomingKeys: upcoming.map(\.playbackKey)),
            tracks: upcoming)
    }
#endif

    /// Resolves a candidate's stream at scoring quality for
    /// queue-order analysis. Playback-quality resolution for
    /// the winner happens later through the ordinary
    /// pre-resolve path, as in Coda.
#if os(iOS)
    private func resolveScoringStream(for track: Track) async -> URL? {
        let normalized = track.normalizedForLXPlayback()
        if let cached = await MusicCacheManager.shared.anyCachedFileURL(
            playbackKey: normalized.playbackKey) {
            return cached
        }
        let resolution = await resolveStream(
            for: normalized, requestedQuality: .standard,
            announce: false, isStillValid: { true })
        if case .resolved(let stream) = resolution {
            // A trial fragment would analyze as a 30 s track
            // and poison the store for the full song.
            if stream.servedQuality?.lowercased() == "preview" { return nil }
            return stream.url
        }
        return nil
    }
#endif

    /// One queue-order step: escalate acquisition inside the
    /// prepare window, then move the best-scoring analyzed
    /// candidate to the next slot. Play Next entries and the
    /// already-prepared deck-B target are never displaced.
    private func updateQueueOrderPick() {
#if os(iOS)
        let settings = AutoMixSettingsStore.shared.values
        guard settings.enabled, settings.orderEnabled, settings.mode == .smart,
              isPlaying, !isFMMode, !shuffleEnabled, repeatMode != .one,
              !engineTransitionScheduled, !engineTransitionAdopted,
              let current = currentTrack else { return }
        let remaining = duration - livePlaybackTime
        let orderWindow = AutoMixPrepareWindow.seconds(
            dynamicBase: settings.prepareLeadSeconds,
            prepareLead: settings.prepareLeadSeconds,
            triggerRemaining: transitionPlan.map { planTriggerRemaining($0) },
            deckBAllowance: max(12, lastPrepareDuration),
            tailAllowance: cachedTailAllowance)
        guard remaining > 0, remaining <= orderWindow else { return }
        // Upcoming tracks in effective order, excluding the
        // Play Next block (user intent outranks the pick).
        var upcoming: [Track] = []
        var positions: [Int] = []
        for position in (currentIndex + 1)..<effectiveOrder.count {
            let queueIndex = effectiveOrder[position]
            guard queue.indices.contains(queueIndex),
                  !playNextIndices.contains(queueIndex) else { continue }
            upcoming.append(queue[queueIndex].normalizedForLXPlayback())
            positions.append(position)
        }
        guard upcoming.count > 1 else { return }
        // Coda's escalation contract: acquire only while
        // the pick is unsatisfied, and downloads yield to
        // the playback-quality prefetch while it is in
        // flight.
        if !queueOrderSelector.lastPickSatisfies {
            queueOrderSelector.acquire(
                remaining: upcoming, mayDownload: preResolveTask == nil)
        }
        let config = settings.plannerConfig(outgoingBPM: transitionOutgoingAnalysis?.bpm)
        guard let winner = queueOrderSelector.pick(
            outgoing: current.normalizedForLXPlayback(),
            outgoingAnalysis: transitionOutgoingAnalysis,
            pool: queueOrderSelector.pool(remaining: upcoming),
            plannerConfig: config,
            outgoingLyricLineEnds: outgoingLyricTiming()?.lineEnds ?? []),
              let winnerIndex = upcoming.firstIndex(where: { $0.playbackKey == winner.playbackKey }),
              winnerIndex != 0 else { return }
        // Commit only while deck-B preparation can still
        // follow the change (its key-mismatch path reloads).
        let winnerPosition = positions[winnerIndex]
        let nextPosition = positions[0]
        let queueIndex = effectiveOrder.remove(at: winnerPosition)
        effectiveOrder.insert(queueIndex, at: nextPosition)
        queueOrderSelector.noteRound(chosen: winner, pool: upcoming)
        transitionLog("智能顺序", detail: String(
            format: "order lookahead applied：下一首改为《%@》（兼容度最优）", winner.name))
#endif
    }

    // MARK: - Background handoff machinery

    /// The track a natural advance would start, without
    /// mutating playback state. Mirrors `advanceToNext`:
    /// FM upcoming, repeat-one replay, effective successor,
    /// repeat-all wrap (reshuffled cycle under shuffle).
    private func peekNextTrack() -> Track? {
        if isFMMode { return fmUpcoming.first }
        guard !effectiveOrder.isEmpty, currentIndex >= 0 else { return nil }
        if repeatMode == .one { return queue[effectiveOrder[currentIndex]] }
        let nextPosition = currentIndex + 1
        if nextPosition < effectiveOrder.count {
            return queue[effectiveOrder[nextPosition]]
        }
        guard repeatMode == .all else { return nil }
        if shuffleEnabled {
            return pendingCycleOrderForPeek().first.map { queue[$0] }
        }
        return queue[effectiveOrder[0]]
    }

    /// Natural-advance target for cover prefetch and other
    /// next-track preparation outside the service.
    var naturalNextTrack: Track? { peekNextTrack() }

    /// The next `limit` tracks a natural advance would start,
    /// in order, without mutating playback state. Repeat-one
    /// has no next (the current song replays), so pre-resolve
    /// windows stay empty under it.
    private func peekUpcomingTracks(limit: Int) -> [Track] {
        if repeatMode == .one, !isFMMode { return [] }
        if isFMMode { return Array(fmUpcoming.prefix(limit)) }
        guard !effectiveOrder.isEmpty, currentIndex >= 0, limit > 0 else { return [] }
        let currentQueueIndex = effectiveOrder[currentIndex]
        var result: [Track] = []
        var cycle = effectiveOrder
        var position = currentIndex + 1
        while result.count < limit {
            if position >= cycle.count {
                guard repeatMode == .all else { break }
                cycle = shuffleEnabled ? pendingCycleOrderForPeek() : effectiveOrder
                position = 0
                if cycle.isEmpty { break }
            }
            let queueIndex = cycle[position]
            if queueIndex == currentQueueIndex { break }
            result.append(queue[queueIndex])
            position += 1
        }
        return result
    }

#if os(iOS)
    /// Warms the LX resolve cache for the next two queue entries
    /// at the tier each start will request. The曲末 handoff
    /// preparation (last 20 s) and a manual skip then consume a
    /// ready direct link instead of resolving at the switch.
    /// Runs on playback start and on every queue mutation; the
    /// service cancels pre-resolves that left the window.
    /// LX 预解析刷新。limitOverride 供切歌分片
    /// （#138 P8）分两片调用：第一片只暖下一首，
    /// 第二片补下下首；nil 时按前后台口径（后台
    /// 只预解析下一首：第 2 首的竞速多源 JS+HTTP
    /// 突发等切歌后再说，曲末衔接预解析不受影响）。
    private func refreshLXPreResolves(limitOverride: Int? = nil) {
        let mode = SettingsManager.shared.playbackSourceMode
        guard mode != .official
            || UserDefaults.standard.bool(forKey: "moumusic.vipThirdPartyFallback") else {
            LXUserAPIService.shared.cancelAllPreResolves()
            return
        }
        let currentKey = currentTrack?.playbackKey
        let entries: [(track: Track, quality: String)] = peekUpcomingTracks(limit: limitOverride ?? (isInBackground ? 1 : 2))
            .filter { track in
                track.playbackKey != currentKey
                    && DownloadManager.shared.record(for: track) == nil
            }
            .map { track in
                let normalized = track.normalizedForLXPlayback()
                let (requested, _) = resolveRequest(
                    for: normalized,
                    selectionTier: SettingsManager.shared.effectiveAudioQuality)
                return (track: normalized, quality: requested.rawValue)
            }
        guard !entries.isEmpty else {
            LXUserAPIService.shared.cancelAllPreResolves()
            return
        }
        LXUserAPIService.shared.preResolve(entries: entries)
    }

    /// 切歌后 LX 预解析分片（#138 P8）：出声后第一
    /// 片只暖下一首（手动跳歌与曲末衔接都先受益），
    /// 第二片再补下下首。后台口径不变：后台只预解
    /// 析下一首且立即执行，保曲末衔接预备窗。分片
    /// 以 generation 守卫，快速连切时旧片不执行；
    /// 预备窗内的全量预解析（schedulePreResolve）
    /// 不受分片影响、语义不变。
    private func scheduleTrackChangePreResolves(generation: Int) {
        trackChangeSliceTask?.cancel()
        guard !isInBackground else {
            refreshLXPreResolves()
            return
        }
        trackChangeSliceTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: TrackChangeSlice.preResolveNext)
            guard !Task.isCancelled, let self,
                  generation == self.resolveGeneration else { return }
            self.refreshLXPreResolves(limitOverride: 1)
            try? await Task.sleep(for: TrackChangeSlice.preResolveSecond)
            guard !Task.isCancelled,
                  generation == self.resolveGeneration else { return }
            self.refreshLXPreResolves(limitOverride: 2)
        }
    }
#endif

    /// Mid-playback stall watchdog (#125): a position frozen for
    /// ≥8 s while playing (not seeking/scrubbing, not within 2 s
    /// of the end) means the current direct link died or the CDN
    /// stalled. Recovery reuses retryAfterBadSource (reject URL,
    /// re-resolve, resume at the frozen position, ≤4 rounds then
    /// skip/stop with reason). Suppressed for 20 s after each
    /// trigger so the re-resolve gets room to land.
    fileprivate func updateStallRecovery(position: TimeInterval) {
        let now = Date()
        guard isPlaying, backendHasItem, let track = currentTrack,
              lyricSeekTarget == nil, !isRestoringSeek, !isScrubbing,
              duration > 0, position < duration - 2 else {
            stallAnchorWall = nil
            stallAnchorPosition = position
            return
        }
        // 墙钟锚点（Coda 借鉴 #2）：无锚点、位置倒退
        // （外部 seek 已被上方守卫排除，此为兜底）或
        // 位置推进达到期望的 50% 时重锚；否则墙钟
        // 累计满 8 秒即判定卡住。倍速参与期望换算，
        // 0.5× 慢放不误判。
        guard let anchorWall = stallAnchorWall else {
            stallAnchorWall = now
            stallAnchorPosition = position
            return
        }
        let wallDelta = now.timeIntervalSince(anchorWall)
        let advanced = position - stallAnchorPosition
        let expected = wallDelta * Double(max(playbackRate, 0.5))
        if advanced < 0 || advanced >= expected * 0.5 {
            stallAnchorWall = now
            stallAnchorPosition = position
            return
        }
        guard wallDelta >= 8 else { return }
        guard now >= stallRecoverySuppressedUntil else { return }
        stallAnchorWall = nil
        stallRecoverySuppressedUntil = now.addingTimeInterval(20)
#if os(iOS)
        let stalledURL = currentResolvedURL
#else
        let stalledURL: URL? = engine.currentItem?.asset is AVURLAsset
            ? (engine.currentItem?.asset as? AVURLAsset)?.url : nil
#endif
        var stallDetail: [String] = [
            String(format: "卡住位置 %.1f / %.1f 秒", position, duration),
            String(format: "墙钟判据：8 秒内位置推进 %.2f 秒（倍速 %.2f×，阈值 50%%）",
                   advanced, Double(playbackRate)),
        ]
#if os(iOS)
        stallDetail.append("播放链：\(activeBackend == .engine ? "engine" : "player")")
#endif
        stallDetail.append("地址主机：\(stalledURL?.host ?? "-")")
        stallDetail.append("处理：拒绝当前地址、重新解析并从卡住位置续播（上限四轮）")
        DiagnosticLogStore.shared.append(
            level: .warning, category: "播放卡住",
            message: "《\(track.name)》播放卡住，自动换源续播",
            detail: stallDetail.joined(separator: "\n"))
#if os(iOS)
        // The flight recorder's whole point: spell the
        // knob writes out at the moment something looks
        // wrong (no-op while the trace is off).
        enginePlayer?.dumpEngineTrace(reason: "stall")
#endif
        if let url = stalledURL {
            retryAfterBadSource(track: track, url: url,
                                generation: resolveGeneration,
                                reason: "播放卡住（墙钟 8 秒位置推进不足）")
        } else {
            // No resolved URL on record (local file path): restart
            // the same track at the frozen position.
            startPlaying(track, indexUnchanged: true,
                         resumeAt: position > 3 ? position : nil,
                         preserveTrackQualityOverride: true,
                         autoAdvance: currentStartWasAutoAdvance)
        }
    }

    /// Per-tick handoff upkeep, driven by the shared position tick
    /// (AVPlayer periodic observer / engine ticker): start the next
    /// track's pre-resolve inside the last 20 s, arm the end
    /// watchdog inside the last 3 s, and revive a system-stopped
    /// engine before the listener notices a frozen position.
    private func updateHandoffPreparation(position: TimeInterval) {
        guard isPlaying, backendHasItem, currentTrack != nil, duration > 0 else { return }
#if os(iOS)
        if activeBackend == .engine {
            enginePlayer?.recoverIfStopped()
        }
#endif
        let remaining = duration - position
        guard remaining > 0 else { return }
        // Preparation window (#125): base 40 s, widened when the
        // last preparation ran slow (dynamic lead time instead of
        // a fixed slice), and never shorter than the AutoMix
        // preparation lead time. The LX cache pre-resolve for the next
        // two entries already runs from track start; this window
        // covers the full stream resolve + item pre-buffer.
        let dynamicBase = max(40, lastPrepareDuration * 2 + 12)
        // No fixed 65 s floor: the slider's low档 must
        // mean something. The window is the wider of the
        // dynamic base and the slider, floored by what
        // the locked plan needs (its trigger plus the
        // deck-B preparation allowance) so a short track
        // or an early out point cannot starve the seam.
        let prepareWindow = autoMixEnabled
            ? AutoMixPrepareWindow.seconds(
                dynamicBase: dynamicBase,
                prepareLead: AutoMixSettingsStore.shared.prepareLeadSeconds,
                triggerRemaining: transitionPlan.map { planTriggerRemaining($0) },
                deckBAllowance: max(12, lastPrepareDuration),
                tailAllowance: cachedTailAllowance)
            : dynamicBase
        // Analysis runs ahead of the preparation window:
        // staging a FLAC for analysis can take most of
        // the window on a slow link, and a plan that
        // locks after the arm point degrades the seam.
        // The plan computation is store-cheap when both
        // analyses exist; deck-B preparation and the
        // stream pre-resolve stay in the window below
        // (a resolved URL must stay fresh).
        if autoMixEnabled, remaining <= max(prepareWindow, 180) {
            computeTransitionPlanIfNeeded()
        }
        // One budget for resolve + analysis + deck-B:
        // the pre-resolve starts early enough that the
        // incoming direct link is in hand before the
        // arm point, even when the user's prepare
        // window is narrower than the measured costs.
        // Deck-B pre-decode itself stays in the prepare
        // window (an idle reader risks a CDN timeout).
        let resolveLead = autoMixEnabled
            ? AutoMixHandoffBudget.leadSeconds(
                prepareWindow: prepareWindow,
                resolveBudget: AutoMixHandoffBudget.resolveBudget(
                    samples: resolveDurationSamples),
                analysisBudget: AutoMixHandoffBudget.analysisBudget,
                deckBAllowance: max(12, lastPrepareDuration),
                tailAllowance: cachedTailAllowance)
            : prepareWindow
        if remaining <= resolveLead {
            schedulePreResolveIfNeeded(remaining: remaining)
        }
        if remaining <= prepareWindow, autoMixEnabled {
            updateQueueOrderPick()
            computeTransitionPlanIfNeeded()
            retryEngineChainIfNeeded()
            prepareDeckBIfNeeded()
        }
        if remaining <= 3 {
            armEndWatchdog(remaining: remaining)
        }
#if os(iOS)
        updateQueuePrefetch()
#endif
        prefetchAutoPlayIfNeeded()
        if autoMixEnabled {
            beginTransitionIfNeeded()
        }
    }

    private func schedulePreResolveIfNeeded(remaining: TimeInterval) {
        // Repeat-one restarts the same item in place; there is no
        // next track to prepare.
        guard repeatMode != .one else { return }
        // Normalize first: startPlaying resolves the normalized track,
        // and normalization can change the playbackKey (source alias
        // mapping), so the preparation must be keyed — and resolved —
        // against the normalized identity.
        guard let next = peekNextTrack()?.normalizedForLXPlayback() else { return }
        let key = next.playbackKey
        if let prepared = preparedNext, prepared.trackKey == key, prepared.isFresh {
            return
        }
        if preResolveTargetKey == key, preResolveTask != nil { return }
        if let failure = preResolveFailure, failure.key == key,
           Date().timeIntervalSince(failure.at) < 6 {
            return
        }
        preResolveTask?.cancel()
        preResolveTargetKey = key
        EnergyDiagnostics.shared.notePreResolveStarted()
        beginHandoffBackgroundTask(reason: "预解析下一首")
        let budgetDetail = autoMixEnabled
            ? String(format: "衔接预算：解析 %.0f 秒（P95 自适应）+ 分析 %.0f 秒 + deckB %.0f 秒",
                     AutoMixHandoffBudget.resolveBudget(samples: resolveDurationSamples),
                     AutoMixHandoffBudget.analysisBudget,
                     max(12, lastPrepareDuration))
            : ""
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "开始预备下一首：《\(next.name)》",
            detail: String(format: "当前曲剩余 %.1f 秒，后台完成取链与播放器预备", remaining)
                + (budgetDetail.isEmpty ? "" : "\n" + budgetDetail))
        let startedAt = Date()
        preResolveTask = Task { [weak self] in
            guard let self else { return }
            await self.performPreResolve(next: next, startedAt: startedAt,
                                         remainingAtStart: remaining)
        }
    }

    private func performPreResolve(next: Track, startedAt: Date,
                                   remainingAtStart: TimeInterval) async {
        let key = next.playbackKey
        // The next track starts with no per-track override (startPlaying
        // clears it), so its request tier is the settings selection.
        let selection = SettingsManager.shared.effectiveAudioQuality
        let (requested, _) = resolveRequest(for: next, selectionTier: selection)
        let resolution = await resolveStream(
            for: next, requestedQuality: requested, announce: false
        ) { [weak self] in
            self?.preResolveTargetKey == key
        }
        guard preResolveTargetKey == key else { return }
        // Feed the adaptive resolve budget with the
        // measured cost of this resolve (network paths
        // only; a superseded resolve says nothing about
        // source speed).
        switch resolution {
        case .resolved, .failed, .noURL:
            recordResolveDuration(Date().timeIntervalSince(startedAt))
        case .superseded, .burstBlocked, .noSourceAvailable:
            break
        }
        switch resolution {
        case .resolved(let stream):
            var avItem: AVPlayerItem?
            var avAsset: AVURLAsset?
            var avMirrorLoader: MirroringResourceLoader?
            var avMirrorEntryID: String?
#if os(iOS)
            if desiredBackend(for: next) == .engine {
                // Engine chain: load the next asset's metadata and
                // pre-create its reader so the switch only has to
                // reconfigure the graph and start the pump. Any
                // standby probe from an earlier AVPlayer-chain
                // preparation is stale now — clear it so the
                // standby state matches the new preparation.
                standbyPlayer?.replaceCurrentItem(with: nil)
                let player = enginePlayer ?? makeEnginePlayer()
                enginePlayer = player
                await player.prepare(url: stream.url, logLabel: next.name)
            } else {
                // Byte mirror (Coda borrow #8): the standby
                // probe's buffering already pulls the head of
                // the file; mirroring records those bytes so
                // the consumed start keeps filling the same
                // mirror instead of downloading twice.
                let mirrored = await makeMirroredAsset(
                    track: next, url: stream.url,
                    requestedQuality: requested, stream: stream)
                let asset = mirrored?.asset ?? (Self.needsPreciseTiming(stream.url)
                    ? AVURLAsset(url: stream.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                    : AVURLAsset(url: stream.url))
                avMirrorLoader = mirrored?.loader
                avMirrorEntryID = mirrored?.entryID
                let item = AVPlayerItem(asset: asset)
                item.preferredForwardBufferDuration = 30
                avAsset = asset
                avItem = item
                // Warm the asset (manifest / headers / first range)
                // so the item is playable the moment it is swapped in.
                _ = try? await asset.load(.isPlayable)
                // Pre-buffer probe in a standby player (#125):
                // an item only accumulates forward buffer while
                // attached to a player, so this probe waits
                // paused in the standby, warming the asset and
                // its connection. The probe is standby-owned
                // for its whole life: an AVPlayerItem cannot be
                // re-associated with a second AVPlayer (#126
                // crash), so at consume time the probe is
                // discarded and the main chain builds a fresh
                // item from this warmed asset.
                // 切歌分片（#138 P8）：预备窗剩余充足
                // 时探针挂载延后分片执行，不与当前曲
                // 播放帧抢资源；剩余不足时立即挂载保
                // 衔接。探针内容与消费口径不变。
                let remainingNow = remainingAtStart
                    - Date().timeIntervalSince(startedAt)
                if remainingNow > TrackChangeSlice.standbyProbeMinRemaining {
                    try? await Task.sleep(for: TrackChangeSlice.standbyProbe)
                }
                // Re-check the target after the asset-load await:
                // a superseded preparation must not attach its
                // probe over a newer preparation's probe.
                if preResolveTargetKey == key {
                    let standby = standbyPlayer ?? AVPlayer()
                    standbyPlayer = standby
                    standby.volume = 0
                    standby.replaceCurrentItem(with: item)
                    standby.pause()
                }
            }
#endif
            guard preResolveTargetKey == key else {
                // Superseded after the probe was attached: do
                // not leave an orphan probe holding the standby
                // (a newer probe may already have replaced it —
                // the identity check keeps that one intact).
                if let avItem, standbyPlayer?.currentItem === avItem {
                    standbyPlayer?.replaceCurrentItem(with: nil)
                }
                avMirrorLoader?.invalidate()
#if os(iOS)
                if let avMirrorEntryID {
                    Task { await MusicCacheManager.shared.abandonMirror(entryID: avMirrorEntryID) }
                }
#endif
                return
            }
            lastPrepareDuration = Date().timeIntervalSince(startedAt)
            // Replacing a preparation must retire its mirror
            // session, or the entry leaks and blocks caching
            // for that track all process long (review P1-5).
            dropPreparedNext()
            preparedNext = PreparedNext(
                trackKey: key,
                requestedQuality: requested,
                sourceMode: SettingsManager.shared.playbackSourceMode,
                stream: stream,
                preparedAt: Date(),
                avItem: avItem,
                avAsset: avAsset,
                mirrorLoader: avMirrorLoader,
                mirrorEntryID: avMirrorEntryID
            )
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "下一首预备完成：《\(next.name)》",
                detail: [
                    String(format: "预备耗时 %.2f 秒", Date().timeIntervalSince(startedAt)),
                    "来源：\(stream.sourceLabel ?? "-")",
                    "地址主机：\(stream.url.host ?? "-")",
                ].joined(separator: "\n"))
#if os(iOS)
            // The direct link just landed: chain the
            // second-next LX warm-up, and let analysis
            // planning and the byte prefetch react now
            // instead of on the next position tick — one
            // scheduler for resolve, analysis and
            // prefetch, not three.
            refreshLXPreResolves(limitOverride: 2)
            if autoMixEnabled {
                computeTransitionPlanIfNeeded()
                updateQueuePrefetch()
            }
#endif
        case .superseded:
            break
        case .burstBlocked(let count):
            logPreResolveFailure(next: next, reason: "30 秒内反复解析 \(count) 次")
        case .noSourceAvailable:
            logPreResolveFailure(next: next, reason: "没有可用的播放音源")
        case .failed(let error):
            logPreResolveFailure(next: next, reason: error.localizedDescription)
        case .noURL(let detail):
            logPreResolveFailure(next: next, reason: detail ?? "音源未返回可用地址")
        }
        if preResolveTargetKey == key {
            preResolveTask = nil
            preResolveTargetKey = nil
        }
    }

    private func logPreResolveFailure(next: Track, reason: String) {
        preResolveFailure = (next.playbackKey, Date())
        // A failed preparation is not yet a failed handoff: the real
        // start resolves again (and its failure path retries/skips).
        DiagnosticLogStore.shared.append(
            level: .warning, category: "后台衔接",
            message: "下一首预备失败：《\(next.name)》",
            detail: "\(reason)\n曲末将按正常流程重新解析。")
    }

    /// Hands the prepared stream to a starting track when it still
    /// matches what that start would request (same track, tier and
    /// source mode, fresh, URL not since rejected).
    private func consumePreparedNext(for track: Track,
                                     requestedQuality: AudioQuality) -> ConsumedPrepared? {
        guard let prepared = preparedNext else { return nil }
        let key = track.playbackKey
        guard prepared.trackKey == key else { return nil }
        let urlText = prepared.stream.url.absoluteString
        guard prepared.requestedQuality == requestedQuality,
              prepared.sourceMode == SettingsManager.shared.playbackSourceMode,
              prepared.isFresh,
              !(playbackRejects[key]?.contains(urlText) ?? false),
              !(previewRejects[key]?.contains(urlText) ?? false),
              !prepared.stream.url.isFileURL
                || FileManager.default.fileExists(atPath: prepared.stream.url.path) else {
            dropPreparedNext()
            DiagnosticLogStore.shared.append(
                level: .info, category: "后台衔接",
                message: "预备结果已过期，重新解析",
                detail: "《\(track.name)》的预备与当前请求不一致（音质/音源模式变化、地址过期或已被拒）。")
            return nil
        }
        preparedNext = nil
        // The standby probe is discarded here, never adopted by
        // the main player: an AVPlayerItem that has been
        // associated with one AVPlayer cannot be associated
        // with another, even after detach (#126 crash —
        // NSInvalidArgumentException in startAVPlayerItem).
        // The main chain builds a fresh item from the warmed
        // asset; the probe's forward ranges do not transfer,
        // but the asset's loaded tracks and connection do.
        let buffered: Double = prepared.avItem?.loadedTimeRanges.first
            .map { $0.timeRangeValue.duration.seconds } ?? 0
        if let item = prepared.avItem, standbyPlayer?.currentItem === item {
            standbyPlayer?.replaceCurrentItem(with: nil)
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "衔接命中预解析：《\(track.name)》",
            detail: String(format: "直接使用曲末前备好的地址起播，不再联网等待。预缓冲 %.1f 秒（待命探针已摘除，主链以同一 asset 新建条目）。", buffered))
        return ConsumedPrepared(stream: prepared.stream,
                                asset: prepared.avAsset,
                                mirrorLoader: prepared.mirrorLoader,
                                mirrorEntryID: prepared.mirrorEntryID,
                                standbyBufferedSeconds: buffered)
    }

    private func dropPreparedNext() {
#if os(iOS)
        preparedNext?.mirrorLoader?.invalidate()
        if let entryID = preparedNext?.mirrorEntryID {
            Task { await MusicCacheManager.shared.abandonMirror(entryID: entryID) }
        }
#endif
        preparedNext = nil
        standbyPlayer?.replaceCurrentItem(with: nil)
#if os(iOS)
        enginePlayer?.discardPrepared()
#endif
    }

    /// Backstop for a missed end-of-track event. The AVPlayer end
    /// notification and the engine pump's played-back completion are
    /// both normally reliable, but a system-stopped engine or a
    /// suspended callback would otherwise leave the queue frozen at
    /// the end position forever. Fires only when the position is at
    /// the end and the end was not already handled for this
    /// generation, so it can never double-advance.
    private func armEndWatchdog(remaining: TimeInterval) {
        guard endWatchdogTask == nil else { return }
        let generation = resolveGeneration
        endWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining + 2.5))
            guard let self, !Task.isCancelled else { return }
            self.endWatchdogTask = nil
            guard generation == self.resolveGeneration,
                  self.endHandledGeneration != generation,
                  self.isPlaying, self.duration > 0 else { return }
            let position = self.backendPosition
            let backendEnded: Bool = {
#if os(iOS)
                if self.activeBackend == .engine {
                    return self.enginePlaybackEnded || !(self.enginePlayer?.isPlaying ?? false)
                }
#endif
                return self.engine.timeControlStatus == .paused
                    && position >= self.duration - 1.5
            }()
            guard backendEnded || position >= self.duration - 0.5 else { return }
            DiagnosticLogStore.shared.append(
                level: .warning, category: "后台衔接",
                message: "结束看门狗触发衔接",
                detail: String(format: "曲末事件未到，位置 %.1f / %.1f 秒，按正常结束推进。", position, self.duration))
            self.handleItemEnded()
        }
    }

    /// Terminal stop for a failed start: state, lock screen and the
    /// handoff background task all settle together so the system
    /// surfaces never claim playback that is not happening.
    private func stopAfterPlaybackFailure() {
        isPlaying = false
        handoffAwaitingFirstAudio = false
        NowPlayingManager.shared.updateElapsed(nowPlayingAnchorElapsed, rate: nowPlayingAnchorRate)
        endHandoffBackgroundTask(reason: "播放失败停下")
    }

    /// Auto-advance failure fallback: skip to the next track and
    /// keep the queue playing instead of silently ending it. Bounded
    /// by the shared consecutive-failure budget so a dead source
    /// cannot spin through the whole queue.
    private func skipAfterHandoffFailure(track: Track, reason: String) {
        consecutiveFailures += 1
        guard consecutiveFailures < 5 else {
            DiagnosticLogStore.shared.append(
                level: .error, category: "后台衔接",
                message: "连续衔接失败，已停下队列",
                detail: "《\(track.name)》：\(reason)\n连续失败 \(consecutiveFailures) 首，不再自动跳过。")
            FeedbackCenter.shared.show("连续多首播放失败，已停止播放", kind: .failure)
            stopAfterPlaybackFailure()
            return
        }
        DiagnosticLogStore.shared.append(
            level: .warning, category: "后台衔接",
            message: "衔接失败，跳下一首继续播",
            detail: "《\(track.name)》：\(reason)\n连续失败 \(consecutiveFailures) 首。")
        advanceToNext(userInitiated: false)
    }

    /// First audio of an auto-advanced track: the handoff is done,
    /// release the background task and log the audible gap.
    private func handoffFirstAudioReached() {
        guard handoffAwaitingFirstAudio else { return }
        handoffAwaitingFirstAudio = false
        let gap = lastTrackEndedAt.map { Date().timeIntervalSince($0) }
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "衔接完成：《\(currentTrack?.name ?? "-")》已出声",
            detail: gap.map { String(format: "曲末到出声间隔 %.2f 秒", $0) } ?? "无曲末间隔记录")
        endHandoffBackgroundTask(reason: "下一首已出声")
    }

    /// 会话策略单一事实源（Coda 借鉴 #1）：.playback +
    /// mode .default + routeSharingPolicy .longFormAudio
    /// ——系统对长音频的保活与锁屏呈现优待（longFormAudio
    /// 是 RouteSharingPolicy 而非 Mode，Coda 同款用法）；
    /// 与现有语义不冲突：类别仍 .playback（后台
    /// 播放/锁屏控件不变）、mixWithOthers 选项照旧、
    /// AVAudioEngine 自解码链不受 policy 影响。全部
    /// setCategory 站点统一走本策略，避免漂移；
    /// 与其他音频同时播放时 policy 回 .default
    /// （Coda PlayerServiceIOS 同口径）。
#if os(iOS)
    static var audioSessionMode: AVAudioSession.Mode { .default }

    static func audioSessionPolicy(mixing: Bool) -> AVAudioSession.RouteSharingPolicy {
        mixing ? .default : .longFormAudio
    }
#endif

    /// Re-asserts the playback audio session. The category is set at
    /// runtime start, but interruptions, media-service resets and
    /// settings toggles can deactivate or reconfigure it; every
    /// track start re-activates so background playback never begins
    /// on a dead session.
    private func activateAudioSession() {
#if os(iOS)
        do {
            let mixOptions: AVAudioSession.CategoryOptions = UserDefaults.standard.bool(forKey: "moumusic.mixWithOthers") ? [.mixWithOthers] : []
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: Self.audioSessionMode, policy: Self.audioSessionPolicy(mixing: !mixOptions.isEmpty), options: mixOptions)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "后台衔接",
                message: "音频会话激活失败",
                detail: error.localizedDescription)
        }
#endif
    }

    private func beginHandoffBackgroundTask(reason: String) {
#if os(iOS)
        guard handoffBackgroundTask == .invalid else { return }
        handoffBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "TrackHandoff"
        ) { [weak self] in
            Task { @MainActor in
                self?.endHandoffBackgroundTask(reason: "系统到期强制释放")
            }
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "已申请后台延长期",
            detail: "原因：\(reason)")
#endif
    }

    private func endHandoffBackgroundTask(reason: String) {
#if os(iOS)
        guard handoffBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(handoffBackgroundTask)
        handoffBackgroundTask = .invalid
        DiagnosticLogStore.shared.append(
            level: .info, category: "后台衔接",
            message: "已释放后台延长期",
            detail: "原因：\(reason)")
#endif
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
            let seconds = self.backendPosition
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
        let seconds = backendPosition
        if seconds.isFinite, duration > 30, seconds > duration - 3 { return }
        let key = track.playbackKey
        let rejected = playbackRejects[key] ?? []
        // 同一地址的重复失败回调（状态观察 + 失败通知）只处理一次。
        if rejected.contains(url.absoluteString) { return }
        // 每个地址最多让四轮换源；预算耗尽后不能静默停在坏条目上：
        // 衔接场景跳下一首继续播，手动播放明确停下并提示。
        guard rejected.count < 4 else {
            if currentStartWasAutoAdvance {
                skipAfterHandoffFailure(track: track, reason: "换源四轮仍失败：\(reason)")
            } else {
                DiagnosticLogStore.shared.append(
                    level: .error, category: "播放换源",
                    message: "《\(track.name)》换源四轮仍失败，已停止播放",
                    detail: reason)
                FeedbackCenter.shared.show("《\(track.name)》音源不可用，已停止播放", kind: .failure)
                stopAfterPlaybackFailure()
            }
            return
        }
        playbackRejects[key, default: []].insert(url.absoluteString)
#if os(iOS)
        // 音乐缓存文件播放失败：删掉坏条目，下次启动不再命中。
        if url.isFileURL {
            Task { await MusicCacheManager.shared.removeEntry(forFileURL: url) }
        }
#endif
        DiagnosticLogStore.shared.append(
            level: .warning, category: "播放换源",
            message: "《\(track.name)》当前音源不可用，正在换源",
            detail: "\(reason)\n地址主机：\(url.host ?? "-")"
        )
        let shortReason = reason.count > 40 ? String(reason.prefix(40)) + "…" : reason
        FeedbackCenter.shared.show("音源地址无法播放（\(shortReason)），正在换源重试", kind: .failure)
        let resumeAt = progress > 3 ? progress : nil
        startPlaying(track, indexUnchanged: true, resumeAt: resumeAt,
                     preserveTrackQualityOverride: true,
                     autoAdvance: currentStartWasAutoAdvance)
    }

    // MARK: - Source resolution

    /// The tier a track's stream should be requested at, given the
    /// user's selection. Shared by `startPlaying` and the handoff
    /// pre-resolve so a prepared stream is requested at exactly the
    /// tier its start will ask for.
    private func resolveRequest(for track: Track, selectionTier: AudioQuality)
        -> (requested: AudioQuality, cappedForProcessing: Bool) {
#if os(iOS)
        // 处理开启时走引擎链自解码，任何档位都按所选请求，不再封顶。
        // 只有引擎链已为本曲失败、回退兼容模式（AVPlayer + tap）时，
        // 才按旧逻辑把请求封顶到可挂 tap 的 320k，保证处理仍生效；
        // 封顶只改请求档，徽标显示真实播放档，菜单提示说明回退中。
        if MoumusicEqualizer.shared.isAudiblyProcessing,
           engineFallbackTrackKeys.contains(track.playbackKey),
           Self.qualityNeedsTapDowngrade(selectionTier) {
            return (.exhigh, true)
        }
#endif
        return (selectionTier, false)
    }

    private func startPlaying(_ track: Track, indexUnchanged: Bool = false,
                              resumeAt: TimeInterval? = nil,
                              preserveTrackQualityOverride: Bool = false,
                              autoAdvance: Bool = false,
                              transitionEntry: Bool = false) {
        // A single-deck AutoMix entry: the outgoing side
        // already faded to silence, so this start fades
        // in even when it lands through a seek.
        startTransitionEntry = transitionEntry
        seekFadeInPending = false
        cancelTransition()
        resolveTask?.cancel()
        lyricsTask?.cancel()
        // 切歌分片（#138 P8）：上一首的未执行分片
        // 作废，本首出声后重新排片。
        trackChangeSliceTask?.cancel()
        trackChangeSliceTask = nil
        transitionPlanTask?.cancel()
        transitionPlanTask = nil
        transitionPlan = nil
        transitionPlanGeneration = -1
        transitionPlanDegraded = false
        transitionPlanSettingsKey = nil
        transitionPlanIncomingKey = nil
        transitionOutgoingAnalysis = nil
        transitionIncomingAnalysis = nil
        transitionIncomingLyricTiming = nil
        singleDeckFadeGeneration = -1
        sleepStopAtTrackEnd = false
#if os(iOS)
        queueOrderSelector.beginPick()
#endif
        let track = track.normalizedForLXPlayback()
        if !preserveTrackQualityOverride {
            trackQualityOverride = nil
        }
        currentStartWasAutoAdvance = autoAdvance
        handoffAwaitingFirstAudio = autoAdvance
        endWatchdogTask?.cancel()
        endWatchdogTask = nil
        // A preparation for a different track is stale the moment
        // playback jumps elsewhere; a preparation for this track is
        // exactly what the resolver is about to consume.
        if let prepared = preparedNext, prepared.trackKey != track.playbackKey {
            dropPreparedNext()
        }
        if let target = preResolveTargetKey, target != track.playbackKey {
            preResolveTask?.cancel()
            preResolveTask = nil
            preResolveTargetKey = nil
        }
        activateAudioSession()
        if autoAdvance {
            beginHandoffBackgroundTask(reason: "曲末衔接")
        }
        // Capture the request for this track before launching the async
        // resolver. Reading `currentQuality` inside that task is racy: a fast
        // next/previous tap can replace the current track and its override
        // before the old task gets scheduled, making the new song inherit the
        // previous song's lossless request.
        let selectionTier = currentQuality
        let (requestedQuality, cappedForProcessing) = resolveRequest(
            for: track, selectionTier: selectionTier)
        // Stop and detach the previous item before starting an asynchronous
        // URL/lyric resolution. Otherwise a fast next/previous tap leaves the
        // old AVPlayerItem audible until the new source responds.
        scrobbleIfNeeded(completed: false)
        listeningAnchor = nil
#if os(iOS)
        stopActiveBackend()
        retireActiveMirror()
#else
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
#endif
        currentTrack = track
        // Fresh track: the resident home gain resets to
        // unity, then a disk-cached analysis (when one
        // exists) eases it to this track's resident level.
        primaryDeckHomeGain = 1
        primaryTrimGain = 1
        cachedTailAllowance = 0
#if os(iOS)
        enginePlayer?.primaryHomeGain = 1
        // Home is unreserved unity until the resident
        // analysis lands; the make-up must not stack on it.
        enginePlayer?.setMasterMakeupDB(0)
#endif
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
        // The position file must name the new track right away, or a
        // kill during source resolution would restore the old track's
        // position file against this track's queue entry.
        persistPosition(progress)
        #if os(iOS)
        // Per-track energy accounting in the background: the
        // counters since the last snapshot describe the
        // previous track's background cadence (tick rate,
        // lyric/Live Activity pushes, gated downloads).
        if isInBackground {
            DiagnosticLogStore.shared.append(
                level: .info, category: "能耗计数",
                message: "后台切歌能耗计数（上一曲区间）",
                detail: EnergyDiagnostics.shared.snapshotAndReset())
        }
        #endif
        // 换歌时清掉上一首的定位状态，并把歌词状态归零（续播会重新锚到恢复位置）。
        lyricSeekTarget = nil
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
        // Snapshot the selection/request for this resolve and reset
        // the badge truth in the same synchronous step as the track
        // change, so no frame can show the previous tier (or a
        // checkmark/hint pair from different resolves).
        qualitySelectionTier = selectionTier
        requestedQualityTier = requestedQuality
        qualityCappedForProcessing = cappedForProcessing
        clearServedQuality(for: track)
        unblockSource = nil
        isTrial = false
        highlightedLyricID = nil
        lastSystemLyricText = nil
        resolvedNeteaseLyricID = nil
        resetListeningSession()
        isPlaying = true
        // Drop the previous track's lyric focus; the revision bump forces
        // word-timed views to redraw against the new track.
        lyricSeekRevision &+= 1
        #if os(iOS)
        NowPlayingManager.shared.updateCurrentLyric(nil)
        lyricsLiveActivityController.stop()
        lyricsNotificationController.stop()
        #endif
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        resolveGeneration += 1
        let generation = resolveGeneration
#if os(iOS)
        // Resident gain from the disk analysis tier (the
        // generation guard inside needs the incremented
        // value).
        applyCachedResidentGain(track: track)
#endif
        // Loading state from the moment the resolve starts: the
        // player shows buffering until the new item produces
        // audio (the position tick keeps it honest afterwards).
        isBuffering = true
#if os(iOS)
        // LX-layer pre-resolves for other tracks stop competing
        // with this start; a pre-resolve for this track is
        // promoted by coalescing instead of duplicated.
        LXUserAPIService.shared.prioritizeForeground(trackKey: track.playbackKey)
#endif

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
                      self.lyricsStore.lyrics.isEmpty, self.lyricsStore.plainText == nil else { return }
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

    /// Builds the AVPlayer item for a resolved URL and starts it
    /// (restore-seek gate included). Extracted from `resolveAndLoad`
    /// so the engine chain can take the same resolved URL instead.
    private func startAVPlayerItem(track: Track, url: URL, asset: AVURLAsset,
                                   generation: Int,
                                   standbyBufferedSeconds: Double? = nil) -> AVPlayerItem {
        // The mounted item is always built fresh here, so it is
        // unassociated by construction: a standby pre-buffer
        // probe must never be re-mounted on this player (an
        // AVPlayerItem cannot be associated with more than one
        // AVPlayer — #126 crash). A handoff start keeps the
        // 30 s forward-buffer target the probe used; a cold
        // start keeps the streaming default.
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = standbyBufferedSeconds == nil ? 0 : 30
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
        engine.volume = chainRestingGain
        // Entry gate (build126 audit): whatever path led here, a
        // standby probe for this asset must be detached before
        // the main chain mounts its own item, so the standby
        // state can never outlive the handoff.
        if let probe = standbyPlayer?.currentItem, probe.asset === asset {
            standbyPlayer?.replaceCurrentItem(with: nil)
        }
        engine.replaceCurrentItem(with: item)
        let seekPosition = pendingSeek
        pendingSeek = nil
        if let seekPosition, seekPosition > 0 {
            // 续播/切音质后需要从保存的位置继续。先定位、后放声：如果先
            // playImmediately，在线流会先从 0 秒出声再跳到续播位置，歌词就会
            // 先跟着开头走再跳行，看起来正是「歌词和声音对不上」。
            // 旧实现 1.2 秒兜底先放声并消费 gate，seek 落地回调再也执行不到
            // 重新锚定，歌词只能等采样环的窄窗口释放（容差 ±0.5 落在目标
            // 之后时窗口永远错过），冷启动 seek 稍慢就整段错位。
            // 现在：等条目 readyToPlay 后再 seek（未就绪时 seek 要等范围
            // 请求与解码、回调迟迟不来），seek 完成（或一次零容差重试后）
            // 才放声，放声时无条件以引擎实际落点重新锚定歌词；两次都失败
            // 则先按引擎实际位置放声，再走普通 seek 通路纠正位置。
            engine.automaticallyWaitsToMinimizeStalling = false
            isRestoringSeek = true
            // 续播：引擎在 seek 生效前一直报 0 秒，先把歌词乐观锚在恢复位置，
            // 落地后以引擎实际位置重新锚定。
            beginLyricSeek(to: seekPosition)
            let gate = PlaybackStartGate()
            let beginPlayback: @MainActor () -> Void = { [weak self] in
                guard let self, gate.take(),
                      generation == self.resolveGeneration,
                      self.engine.currentItem === item else { return }
                self.isRestoringSeek = false
                if self.startTransitionEntry {
                    // Single-deck AutoMix entry through a
                    // seek: start from the fade-out's
                    // silence and fade in on the settings
                    // curve.
                    self.engine.volume = 0
                }
                self.engine.playImmediately(atRate: self.playbackRate)
                if self.startTransitionEntry {
                    self.fadeVolume(
                        to: self.chainRestingGain, duration: 0.8,
                        curve: AutoMixSettingsStore.shared.values.fadeCurve)
                }
                // 歌词时间以引擎实际落点为唯一真相：无论 seek 是正常
                // 落地还是失败兜底，都在这里清掉乐观锚点并按引擎
                // 当前时间重新锚定，声音与歌词从同一位置出发。
                let landed = self.engine.currentTime().seconds
                if landed.isFinite {
                    self.lyricSeekTarget = nil
                    self.progress = landed
                    self.lyricSeekRevision &+= 1
                    self.beginSeekVerification(landed: landed)
                    self.persistPosition(landed)
                }
                self.updateSystemLyric()
                // 系统面与歌词同锚：歌词行未变化时 updateSystemLyric
                // 不发布，锚点必须在这里无条件纠正到落点。
                self.reanchorSystemSurfaces(landed: self.livePlaybackTime)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 等条目就绪再 seek：就绪前的 seek 要等范围请求与解码
                // 就位，回调可能数秒不来。最多等 3 秒，超时也照常 seek
                //（AVPlayer 会排队执行）。
                let readyDeadline = Date().addingTimeInterval(3)
                while item.status == .unknown, Date() < readyDeadline,
                      generation == self.resolveGeneration,
                      self.engine.currentItem === item {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard generation == self.resolveGeneration,
                      self.engine.currentItem === item else { return }
                guard item.status != .failed else {
                    // 条目已失败：放声走失败换源通路，续播窗口必须退出，
                    // 否则歌词锚点会一直卡在恢复位置。
                    beginPlayback()
                    return
                }
                // @MainActor is load-bearing: a local async function
                // does NOT inherit the enclosing Task's isolation, so
                // without it this runs on the cooperative pool and
                // assumeIsolated traps (build #67 launch crash).
                // Isolated to the main actor, the continuation body
                // runs synchronously on the main executor before
                // suspending, which is what makes assumeIsolated
                // sound here. The seek completion resumes the
                // continuation (thread-safe); the awaiting task then
                // continues on the main actor.
                @MainActor
                func seekOnce(tolerance: CMTime) async -> Bool {
                    await withCheckedContinuation { continuation in
                        MainActor.assumeIsolated {
                            self.engine.seek(
                                to: CMTime(seconds: seekPosition, preferredTimescale: 600),
                                toleranceBefore: tolerance, toleranceAfter: tolerance
                            ) { finished in
                                continuation.resume(returning: finished)
                            }
                        }
                    }
                }
                let smallTolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
                var landedOK = await seekOnce(tolerance: smallTolerance)
                guard generation == self.resolveGeneration,
                      self.engine.currentItem === item else { return }
                if !landedOK {
                    // seek 被打断：条目已就绪，零容差重试一次。
                    landedOK = await seekOnce(tolerance: .zero)
                    guard generation == self.resolveGeneration,
                          self.engine.currentItem === item else { return }
                }
                beginPlayback()
                if !landedOK {
                    // 两次 seek 都没落地：已按引擎实际位置放声并锚定
                    // 歌词（音画同步），再走普通 seek 通路把位置纠正到
                    // 恢复点，落地后由 drainSeek 再次以实际位置锚定。
                    self.seek(to: seekPosition)
                }
            }
        } else {
            // Pure online streaming: start as soon as the first data arrives instead of
            // waiting for AVPlayer to buffer ahead; nothing is written to disk.
            engine.automaticallyWaitsToMinimizeStalling = false
            fadeTask?.cancel()
            // During a transition overlap the automation owns
            // the gain (attach already applied the home gain);
            // the entry fade-in must not fight it.
            if fadeEnabled, !transitionOwnsGain { engine.volume = 0 }
            engine.playImmediately(atRate: playbackRate)
            if !transitionOwnsGain {
                fadeVolume(to: chainRestingGain,
                           duration: startTransitionEntry ? 0.8 : 0.6,
                           curve: startTransitionEntry
                               ? AutoMixSettingsStore.shared.values.fadeCurve
                               : nil)
            }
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
        return item
    }

    /// Resolves one track's stream URL and served-quality facts.
    /// Shared by normal starts (`resolveAndLoad`) and the background
    /// handoff pre-resolve, so both run one resolution path and the
    /// pre-resolve cache is the only extra state. `announce` gates
    /// user-facing toasts: a silent pre-resolve collects them into
    /// `ResolvedStream.notices` for replay at consumption.
    /// `isStillValid` replaces the resolve-generation checks: a
    /// normal start passes its generation, a pre-resolve passes its
    /// target key.
    private func resolveStream(for track: Track, requestedQuality: AudioQuality,
                               announce: Bool,
                               isStillValid: @MainActor () -> Bool) async -> StreamResolution {
        guard !Task.isCancelled, isStillValid() else { return .superseded }
        var notices: [String] = []
        func notice(_ text: String) {
            if announce { FeedbackCenter.shared.show(text, kind: .info) } else { notices.append(text) }
        }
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
        // 突发守卫只拦联网解析：本地下载/音乐缓存命中
        // 是廉价路径，不计入也不被拦（build131 复核
        // P2-2）；执法点在下方联网分支入口，本地命中
        // 时撤回本次时间戳。
        let quality = requestedQuality.rawValue
#if os(macOS)
        let isLXCatalogTrack = track.source != nil
#endif
        var resolvedURL: URL?
        var servedByLXQuality: String?
        /// The tier label exactly as the LX source returned it, and
        /// the tier measured from the file header during
        /// resolution. The badge publishes the measured tier as
        /// soon as it exists instead of repeating the label until
        /// the post-play probe settles.
        var servedByLXProviderLabel: String?
        var servedByLXMeasuredTier: String?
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
            resolveBursts[burstKey]?.removeLast()
            resolvedURL = local.fileURL
            servedByLXQuality = local.quality
            servedByLXMeasuredTier = local.quality
            servedBySourceLabel = "本地下载"
        } else if let cached = await MusicCacheManager.shared.entry(
            for: track, requestedQuality: requestedQuality),
            !(playbackRejects[track.playbackKey]?.contains(
                MusicCacheManager.shared.fileURL(for: cached).absoluteString) ?? false),
            !(previewRejects[track.playbackKey]?.contains(
                MusicCacheManager.shared.fileURL(for: cached).absoluteString) ?? false),
            SettingsManager.shared.playbackSourceMode != .official
                || (cached.sourceLabel?.contains("官方") ?? false) {
            // 音乐缓存命中（build131）：同音质重播直接播本地
            // 文件，不再联网解析；条目已通过可播放校验。
            // 若该文件刚在播放中失败被拒、或被判试听片段，
            // 本轮跳过缓存走重新解析，避免坏文件/短片段
            // 反复命中。账号模式只命中官方来源的缓存，
            // 不静默播三方源缓存文件（复核 P1-2/P2-3）。
            resolveBursts[burstKey]?.removeLast()
            await MusicCacheManager.shared.markPlayed(cached)
            resolvedURL = MusicCacheManager.shared.fileURL(for: cached)
            servedByLXQuality = cached.servedQuality
                ?? AudioQuality(rawValue: cached.quality)?.lxType
            servedByLXProviderLabel = cached.providerLabel
            servedBySourceLabel = "音乐缓存"
            servedByPlatform = cached.platform
        } else {
            if recentResolves.count > 6 {
                return .burstBlocked(count: recentResolves.count)
            }
            let sourceValue = (track.source ?? track.sourceMetadata["source"] ?? "")
                .lowercased()
            let isNativeNetease = sourceValue.isEmpty || ["wy", "163", "netease",
                                                           "neteasecloudmusic", "cloudmusic"].contains(sourceValue)
            let isQQMusic = ["tx", "qq", "qqmusic", "qq-music"].contains(sourceValue)
            let playbackMode = SettingsManager.shared.playbackSourceMode
            let hasOfficialAccount = (isNativeNetease && MeloXNeteaseDirectClient.shared.isLoggedIn)
                || (isQQMusic && QQMusicSessionStore.shared.isLoggedIn)
            let hasLXSource = !LXSourceStore.shared.playbackSources.isEmpty
            // Search-only sources (kg/kw, plus legacy
            // am/dz/ytm stored tracks, build132) resolve
            // through the script-free direct-link /
            // cross-match / preview chain in
            // LXUserAPIService, so they must not be stopped
            // here for lacking an LX script or an official
            // account.
            let isSearchSourceTrack = ["kg", "kugou", "kw", "kuwo",
                                       "am", "apple", "applemusic", "apple-music",
                                       "dz", "deezer",
                                       "ytm", "youtube", "youtube-music",
                                       "youtubemusic"].contains(sourceValue)
            // Automatic mode with an enabled LX source goes to the source first (one fast request); the account is
            // only the fallback. Probing the account first cost seconds and often could not deliver the top tiers.
            let thirdPartyFirst = playbackMode == .automatic && hasLXSource
            // Non-official modes also pass without an LX
            // script or account (build131 review P1-A
            // residual): aggregate representatives are
            // usually wy/tx, and resolveMusicURL's tail
            // (anonymous Kugou/Kuwo cross-match, then a
            // labelled preview) can still play them.
            // Official mode keeps the login prompt.
            guard hasLXSource || isSearchSourceTrack
                || playbackMode != .official
                || hasOfficialAccount else {
                return .noSourceAvailable
            }
            // 自动模式：账号只能给出比所选音质低的档位（例如非会员选了环绕声 / 母带，只拿到 320k）时，
            // 先记下账号的结果，再向三方音源要所选音质；三方没有更好的才用回账号的结果。
            var officialFallback: OfficialAudio?
            if playbackMode != .thirdParty, hasOfficialAccount, !thirdPartyFirst,
               let official = await resolveOfficialAudio(
                for: track, quality: requestedQuality
               ) {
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

            // Account-only mode normally never leaves the account. A free account playing a
            // VIP song may opt in (Settings) to a third-party source, with a notice.
            let isVIPSong = track.isVIP || track.fee == 4
            let accountIsVIP = isNativeNetease ? AccountStore.shared.hasActiveVIP
                : (isQQMusic ? (QQMusicSessionStore.shared.isVIP == true) : false)
            let vipFallbackAllowed = playbackMode == .official && resolvedURL == nil && isVIPSong
                && !accountIsVIP && hasLXSource
                && UserDefaults.standard.bool(forKey: "moumusic.vipThirdPartyFallback")
            if vipFallbackAllowed {
                notice("当前账号不是会员，正在使用第三方音源播放会员歌曲")
            } else if resolvedURL == nil, playbackMode == .official, isVIPSong, !accountIsVIP,
                      !isSearchSourceTrack {
                notice("会员歌曲需要会员账号；可在设置里开启「账号模式下用第三方音源播放会员歌曲」")
            }

            // Search-source tracks (kg/kw/am/dz/ytm) have no
            // account route, so they enter the script-free
            // direct-link / cross-match / preview chain in
            // LXUserAPIService even without an LX script and
            // even in official mode (build131 review P1-A).
            if resolvedURL == nil,
               (playbackMode != .official || vipFallbackAllowed || isSearchSourceTrack),
               (hasLXSource || isSearchSourceTrack || playbackMode != .official) {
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
                let lxStartedAt = Date()
                for attempt in 0..<4 {
                    guard !Task.isCancelled, isStillValid() else { return .superseded }
                    do {
                        let candidate = try await LXUserAPIService.shared.resolveMusicURL(
                            for: track,
                            quality: quality,
                            excludingURLs: rejectedPreviewURLs,
                            forceThirdParty: vipFallbackAllowed
                        )
                        // Preview clips are caught after playback starts (see the duration check below), not by a
                        // network probe that used to delay every start by up to 4 s.
                        resolved = candidate
                        break
                    } catch {
                        lastError = error
                        // Each LX resolve is already budget-capped;
                        // when two slow attempts both failed, more
                        // retries only stall the handoff (or the
                        // skip) before the official rescue / failure
                        // path runs. Fast failures keep the full
                        // retry count (provider waking up).
                        if attempt >= 1, Date().timeIntervalSince(lxStartedAt) > 10 {
                            break
                        }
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
                servedByLXProviderLabel = resolved.providerLabel
                servedByLXMeasuredTier = resolved.measuredQuality
                servedBySourceLabel = "LX 第三方音源"
                servedByPlatform = resolved.platform
                if let officialFallback,
                   let officialRank = Self.qualityRank(officialFallback.quality),
                   let thirdRank = Self.qualityRank(resolved.quality), thirdRank >= officialRank {
                    // The third-party source did not beat the account's tier: keep the account stream.
                    resolvedURL = officialFallback.url
                    servedByLXQuality = officialFallback.quality
                    servedByLXProviderLabel = nil
                    servedByLXMeasuredTier = nil
                    servedBySourceLabel = officialFallback.sourceLabel
                    servedByPlatform = nil
                }
                // Only the account-mode fallback is worth a notice: with a third-party source chosen
                // on purpose, "会员歌曲将通过第三方音源播放" is just noise.
                if vipFallbackAllowed, track.isVIP,
                   UserDefaults.standard.object(forKey: "moumusic.vipReminder") as? Bool ?? true {
                    notice("会员歌曲，已通过第三方音源播放")
                }
            } catch {
                guard !Task.isCancelled, isStillValid() else { return .superseded }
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
                    // The caller decides what a source-level error
                    // means: a manual start stops on this song so
                    // the user can read the real error, a background
                    // handoff retries once and then skips.
                    return .failed(error)
                }
            }
            }
        }
#else
        if recentResolves.count > 6 {
            return .burstBlocked(count: recentResolves.count)
        }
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
        guard isStillValid() else { return .superseded }

        // Keep the legacy desktop-only fallback isolated from iOS. iOS must
        // never silently turn a failed source request into another URL.
        if resolvedURL == nil || data?.freeTrialInfo != nil, SettingsManager.shared.enableUnblock {
            if let unblocked = await UnblockService.resolve(track) {
                guard isStillValid() else { return .superseded }
                resolvedURL = unblocked.url
                unblockSource = unblocked.source
                data = nil
                notice(String(localized: "已使用第三方音源：\(unblocked.source)"))
            }
        }
#endif

        guard isStillValid() else { return .superseded }

        guard let url = resolvedURL else {
            let reason = track.playability(privilege: nil,
                                           isLoggedIn: AccountStore.shared.isLoggedIn,
                                           vipType: AccountStore.shared.vipType).reason
            let detail = reason ?? (lastOfficialFailure.isEmpty ? nil : "账号音源未返回完整音频（\(String(lastOfficialFailure.prefix(80)))）")
            return .noURL(detail: detail)
        }

        var stream = ResolvedStream(
            url: url,
            servedQuality: servedByLXQuality,
            providerLabel: servedByLXProviderLabel,
            measuredTier: servedByLXMeasuredTier,
            sourceLabel: servedBySourceLabel,
            platform: servedByPlatform,
            notices: notices
        )
#if os(macOS)
        stream.trialInfo = data?.freeTrialInfo != nil
        stream.durationMs = data?.time
        stream.level = data?.level
#endif
        return .resolved(stream)
    }

    private func resolveAndLoad(_ track: Track, generation: Int,
                                requestedQuality: AudioQuality) async {
        guard !Task.isCancelled, generation == resolveGeneration else { return }
        // 每次重新解析都从「未在续播窗口」开始，避免上一次失败的 seek 让标志位卡住。
        isRestoringSeek = false
        let resolveStartedAt = Date()
        // The loading state raised in startPlaying clears on any
        // exit that did not start playback; once an item is live
        // the position tick owns `isBuffering`.
        var didStartPlayback = false
        defer {
            if generation == resolveGeneration, !didStartPlayback {
                isBuffering = false
            }
        }

        // 曲末衔接：上一首结束前已预解析好的地址直接取用，不等结束
        // 事件后才联网解析（后台联网易被系统挂起）。预解析正在进行
        // 时等它完成取用成果，同一首歌不解析两遍。
        var consumed: ConsumedPrepared?
        if let prepared = consumePreparedNext(for: track, requestedQuality: requestedQuality) {
            consumed = prepared
        } else if preResolveTargetKey == track.playbackKey, let task = preResolveTask {
            await task.value
            guard !Task.isCancelled, generation == resolveGeneration else { return }
            consumed = consumePreparedNext(for: track, requestedQuality: requestedQuality)
        }

        let stream: ResolvedStream
        if let consumed {
            stream = consumed.stream
            for notice in stream.notices { FeedbackCenter.shared.show(notice, kind: .info) }
        } else {
            let resolution = await resolveStream(
                for: track, requestedQuality: requestedQuality, announce: true
            ) { [weak self] in
                self?.resolveGeneration == generation
            }
            guard generation == resolveGeneration else { return }
            switch resolution {
            case .superseded:
                return
            case .burstBlocked(let count):
                if currentStartWasAutoAdvance {
                    skipAfterHandoffFailure(track: track, reason: "30 秒内反复解析 \(count) 次")
                } else {
                    DiagnosticLogStore.shared.append(
                        level: .error, category: "播放音源",
                        message: "《\(track.name)》30 秒内反复解析 \(count) 次，已停止自动换源",
                        detail: "试听/解密地址每次都不同，URL 去重失效；请检查音源或稍后手动重播。"
                    )
                    FeedbackCenter.shared.show("音源反复返回试听片段，已停止自动换源", kind: .failure)
                    stopAfterPlaybackFailure()
                }
                return
            case .noSourceAvailable:
                if currentStartWasAutoAdvance {
                    skipAfterHandoffFailure(track: track, reason: "没有可用的播放音源")
                } else {
                    FeedbackCenter.shared.show("请先登录账号或在设置 → LX 音源中选择播放音源", kind: .failure)
                    stopAfterPlaybackFailure()
                }
                return
            case .failed(let error):
                // 衔接失败先重试一次（同一首歌重新解析），仍失败才
                // 跳下一首；手动播放保持原行为：停在当前歌并报错，
                // 让用户能看清音源错误。
                if currentStartWasAutoAdvance, autoAdvanceRetriesUsed == 0 {
                    autoAdvanceRetriesUsed = 1
                    DiagnosticLogStore.shared.append(
                        level: .warning, category: "后台衔接",
                        message: "衔接解析失败，重试一次",
                        detail: "《\(track.name)》：\(error.localizedDescription)")
                    await resolveAndLoad(track, generation: generation,
                                         requestedQuality: requestedQuality)
                    return
                }
                if currentStartWasAutoAdvance {
                    skipAfterHandoffFailure(track: track, reason: error.localizedDescription)
                } else {
                    consecutiveFailures += 1
                    DiagnosticLogStore.shared.append(
                        level: .error, category: "Playback",
                        message: "播放失败", detail: error.localizedDescription)
                    FeedbackCenter.shared.show("《\(track.name)》播放失败：\(error.localizedDescription)", kind: .failure)
                    stopAfterPlaybackFailure()
                }
                return
            case .noURL(let detail):
                consecutiveFailures += 1
                FeedbackCenter.shared.show(String(localized: "《\(track.name)》无法播放\(detail.map { "：\($0)" } ?? "")"), kind: .failure)
                if consecutiveFailures < 5 {
                    if currentStartWasAutoAdvance {
                        DiagnosticLogStore.shared.append(
                            level: .warning, category: "后台衔接",
                            message: "衔接无可用地址，跳下一首",
                            detail: "《\(track.name)》\(detail.map { "：\($0)" } ?? "")")
                    }
                    advanceToNext(userInitiated: false)
                } else {
                    stopAfterPlaybackFailure()
                }
                return
            case .resolved(let resolved):
                stream = resolved
            }
        }

        consecutiveFailures = 0
        let url = stream.url
        let servedByLXQuality = stream.servedQuality
        let servedByLXProviderLabel = stream.providerLabel
        let servedByLXMeasuredTier = stream.measuredTier
        let servedBySourceLabel = stream.sourceLabel
        let servedByPlatform = stream.platform
#if os(iOS)
        currentResolvedURL = url
#endif
#if os(iOS)
        // Do not publish the requested/provider-advertised tier yet.  Some
        // sources return an Atmos/Master capability label for a URL that is
        // actually ordinary Hi-Res or even 320K.  The badge stays at
        // 检测中 (cleared in startPlaying) until the interim publish
        // below, and receives the verified result after AVFoundation
        // has loaded the audio track.
        servedSourceLabel = servedBySourceLabel
#else
        publishServedQuality(displayRaw: servedByLXQuality ?? stream.level,
                             providerLabel: servedByLXProviderLabel ?? servedByLXQuality ?? stream.level,
                             measuredTier: servedByLXMeasuredTier,
                             basis: servedByLXMeasuredTier != nil ? "解析时文件头实测" : "音源返回标签（macOS 无文件实测）",
                             for: track)
        if stream.trialInfo {
            isTrial = true
            FeedbackCenter.shared.show(String(localized: "VIP 歌曲，当前为试听片段"), kind: .info)
        }
#endif

        // Resolve the asset's audio track before the item goes live: an audio mix
        // attached after playback starts is silently ignored, so the spectrum tap
        // has to be spliced in here or not at all. Sources that refuse byte-range
        // requests never resolve a track — those play untapped and the UI falls
        // back to its decorative animation.
        // A handoff-prepared asset has already loaded its tracks and
        // warmed the connection; reuse it instead of starting cold.
        // Precise timing only for MP3 (VBR seeks otherwise land on an estimated byte offset and the
        // lyrics drift); on other remote formats it makes AVPlayer scan the stream first, which froze
        // loading and fast scrubbing.
        let asset: AVURLAsset
        if let consumedAsset = consumed?.asset {
            asset = consumedAsset
            if desiredBackend(for: track) == .avPlayer {
                activeMirrorLoader = consumed?.mirrorLoader
                activeMirrorEntryID = consumed?.mirrorEntryID
            } else if let mirrorEntryID = consumed?.mirrorEntryID {
                // Processing flipped to the engine chain after
                // preparation: the engine reads the original
                // URL, so the mirror would never fill. Retire
                // it and let the slice fall back to the
                // background download (review P2-5).
                consumed?.mirrorLoader?.invalidate()
                Task { await MusicCacheManager.shared.abandonMirror(entryID: mirrorEntryID) }
            }
        } else if desiredBackend(for: track) == .avPlayer,
                  let mirrored = await makeMirroredAsset(
                      track: track, url: url,
                      requestedQuality: requestedQuality, stream: stream) {
            asset = mirrored.asset
            activeMirrorLoader = mirrored.loader
            activeMirrorEntryID = mirrored.entryID
        } else {
            asset = Self.needsPreciseTiming(url)
                ? AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                : AVURLAsset(url: url)
        }
        // Start streaming immediately: AVPlayer buffers while it plays. The audio track is
        // probed in the background afterwards (spectrum tap + verified quality) instead of
        // delaying the first sound.
        guard generation == resolveGeneration else {
            // Superseded while the mirror session began: do
            // not leave it downloading for a skipped track.
            retireActiveMirror()
            return
        }

#if os(iOS)
        // Interim badge: when resolution already measured the
        // file header, the verified tier shows immediately — the
        // badge never repeats a label the file contradicted.
        // Otherwise the provider label shows, normalized, until
        // the stream measurement settles; semantic tiers (Master /
        // Atmos / Hi-Res …) and unmappable labels stay at 检测中 —
        // verifiedServedQuality withholds them, and canonicalization
        // drops "unknown" — so the badge never repeats a capability
        // claim the file has not backed yet.
        let interimDisplay = servedByLXMeasuredTier != nil
            ? servedByLXQuality
            : verifiedServedQuality(
                providerQuality: servedByLXQuality,
                audioTrack: nil
            )
        if servedByLXQuality?.lowercased() == "preview" {
            isTrial = true
            FeedbackCenter.shared.show(String(localized: "未找到完整音源，当前为 30 秒试听片段"), kind: .info)
        }
        publishServedQuality(
            displayRaw: interimDisplay,
            providerLabel: servedByLXProviderLabel ?? servedByLXQuality,
            measuredTier: servedByLXMeasuredTier,
            basis: servedByLXMeasuredTier != nil
                ? "解析时文件头实测"
                : (Self.canonicalQualityType(interimDisplay) == nil && servedByLXQuality != nil
                    ? "音源返回语义档位或不明标签，待文件实测确认，先显示检测中"
                    : "音源返回标签（待文件实测）"),
            for: track)
#endif

        let item: AVPlayerItem?
#if os(iOS)
        if desiredBackend(for: track) == .engine {
            // Processing is on: the engine chain decodes this URL at
            // the tier the source served — no 320k cap. Quality
            // measurement below still runs against the asset.
            item = nil
            let seekPosition = pendingSeek
            pendingSeek = nil
            loadEngineChain(track: track, url: url, generation: generation,
                            startAt: seekPosition ?? 0, autoplay: true,
                            fadeIn: seekPosition == nil || startTransitionEntry)
            isPlaying = true
        } else {
            item = startAVPlayerItem(track: track, url: url, asset: asset, generation: generation,
                                     standbyBufferedSeconds: consumed?.standbyBufferedSeconds)
        }
#else
        item = startAVPlayerItem(track: track, url: url, asset: asset, generation: generation,
                                 standbyBufferedSeconds: consumed?.standbyBufferedSeconds)
#endif
        didStartPlayback = true

#if os(iOS)
        // 音乐缓存落盘（build131）：起播成功后后台下载同一
        // 直链文件进音乐缓存，同音质重播命中本地文件。试听
        // 片段不缓存；下载歌曲与缓存命中都是本地文件 URL，
        // 天然跳过。写入失败静默，下次重播重新解析。
        if !url.isFileURL, servedByLXQuality?.lowercased() != "preview" {
            let mirrorEntryID = activeMirrorEntryID
            let cacheTrack = track
            let cacheURL = url
            let cacheRequestedQuality = requestedQuality
            let cacheServedQuality = servedByLXQuality
            let cacheProviderLabel = servedByLXProviderLabel
            let cacheSourceLabel = servedBySourceLabel
            let cachePlatform = servedByPlatform
            // 切歌分片（#138 P8）：缓存落盘延后到出声
            // 后分片执行，不与起播缓冲抢带宽；快速连
            // 切时已被切走的曲目不再落盘（下次播放
            // 重新缓存），落盘内容与失败口径不变。
            Task(priority: .utility) { [weak self] in
                try? await Task.sleep(for: TrackChangeSlice.musicCache)
                guard !Task.isCancelled, let self,
                      generation == self.resolveGeneration else { return }
                // Byte mirror active (Coda borrow #8): the
                // stream's own bytes are the cache write, so
                // the slice only marks the fallback point.
                if let mirrorEntryID {
                    await MusicCacheManager.shared.mirrorSlicePassed(entryID: mirrorEntryID)
                    return
                }
                await MusicCacheManager.shared.cacheStream(
                    track: cacheTrack,
                    requestedQuality: cacheRequestedQuality,
                    streamURL: cacheURL,
                    servedQuality: cacheServedQuality,
                    providerLabel: cacheProviderLabel,
                    sourceLabel: cacheSourceLabel,
                    platform: cachePlatform)
            }
        }
#endif

        let providerQualitySnapshot = servedByLXProviderLabel ?? servedByLXQuality
        let resolveMeasuredSnapshot = servedByLXMeasuredTier
        let sourceLabelSnapshot = servedBySourceLabel
        let servedPlatformSnapshot = servedByPlatform
        let resolveSeconds = Date().timeIntervalSince(resolveStartedAt)
        let urlHost = url.host ?? "-"
        let urlExtension = url.pathExtension.isEmpty ? "-" : url.pathExtension.lowercased()
        Task { [weak self, weak item] in
            guard let self else { return }
            let probed = await self.loadAudioTrack(from: asset, timeout: 6)
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
#if os(iOS)
            // The label comes from the stream itself: codec, sample rate, channel count and data rate of
            // the track AVFoundation decodes. A tier the source claims is only shown when those facts
            // support it; when the track cannot be read at all the source's own label stays (unverified).
            let measured = await Self.measuredQuality(claimed: providerQualitySnapshot, track: probed)
            // AVFoundation often cannot read a streamed FLAC in time: then read the file header itself.
            // The header measurement taken during resolution is the
            // same evidence, so it stands when a re-probe fails.
            let fileTier: String?
            let fileUnreachable: Bool
            if measured == nil {
                switch await RemoteAudioInspector.measure(of: url, duration: track.duration) {
                case .tier(let tier):
                    fileTier = tier
                    fileUnreachable = false
                case .unreachable:
                    // The head probe proved the link itself dead:
                    // the resolve-time snapshot came from that
                    // same link, so it no longer counts as file
                    // evidence. Playback failure handling owns
                    // the re-resolve; the badge falls through to
                    // URL inference / provider label.
                    fileTier = nil
                    fileUnreachable = true
                case .inconclusive:
                    fileTier = resolveMeasuredSnapshot
                    fileUnreachable = false
                }
            } else {
                fileTier = nil
                fileUnreachable = false
            }
            // When the file cannot be measured and the source gave no label, the file name still says a lot (QQ
            // prefixes every tier, .flac is lossless).
            let providerUnknown = providerQualitySnapshot == nil || AudioQuality.isUnknownResolvedQuality(providerQualitySnapshot ?? "")
            let urlTier = providerUnknown ? Self.tierFromURL(url) : nil
            let shown = measured ?? fileTier ?? urlTier ?? providerQualitySnapshot
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            // Which evidence decided the displayed tier, so a wrong
            // label can be traced to probe vs header vs source label.
            let shownBasis: String = {
                if measured != nil { return "音频轨道实测" }
                if fileTier != nil { return "文件头实测" }
                if fileUnreachable { return "文件头实测确认地址不可达（显示沿用地址推断/音源标签）" }
                if urlTier != nil { return "地址文件名推断（音源未返回标签）" }
                if providerQualitySnapshot != nil { return "音源返回标签（文件未测出码率，不按 128k 处理）" }
                return "无可用证据"
            }()
            // Settled badge truth: measured tier wins, then the file
            // header, then URL inference, then the provider label —
            // normalized in one place so the badge, hint, downgrade
            //判定 and log all read the same tier.
            self.publishServedQuality(displayRaw: shown,
                                      providerLabel: providerQualitySnapshot,
                                      measuredTier: measured ?? fileTier,
                                      basis: shownBasis,
                                      for: track)
            let canonicalShown = Self.canonicalQualityType(shown)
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
                // A 0 kbps reading means AVFoundation could not estimate
                // the data rate at all — say so instead of logging a
                // fake "0 kbps" measurement.
                let rateLine = $0.bitrate > 0 ? "\(Int($0.bitrate / 1000)) kbps" : "码率未读到"
                return "\(fourCC($0.format)) · \(Int($0.sampleRate)) Hz · \($0.bits > 0 ? "\($0.bits) bit · " : "")\($0.channels) 声道 · \(rateLine)"
            } ?? "无法读取（沿用音源标签）"
            let requestedLabel = requestedQuality.platformLabel(track.source)
            // Rank and label from the canonical tier: a provider
            // vocabulary the LX initializer cannot read (NetEase
            // levels, bitrate labels) must not silently disable the
            // downgrade判定 or leak raw text into the toast.
            let usedLabel = canonicalShown.flatMap(AudioQuality.init(lxType:))?.platformLabel(track.source) ?? "未知"
            let wasDowngraded: Bool = {
                guard let wantedRank = Self.qualityRank(requestedQuality.lxType),
                      let gotRank = Self.qualityRank(canonicalShown) else { return false }
                return gotRank > wantedRank
            }()
            // Compat-fallback cap: the request snapshot is already
            // capped, so wasDowngraded stays false while the badge
            // (320k) differs from the selection. Compare against the
            // selection snapshot to name the cap explicitly.
            let selectionTierSnapshot = self.qualitySelectionTier ?? requestedQuality
            let cappedDowngrade: Bool = {
                guard self.qualityCappedForProcessing,
                      let selectionRank = Self.qualityRank(selectionTierSnapshot.lxType),
                      let gotRank = Self.qualityRank(canonicalShown) else { return false }
                return gotRank > selectionRank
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
            // An intentional preview (served quality
            // "preview", the AM/DZ fallback) is exempt:
            // rejecting it would re-resolve three rounds
            // and then blacklist the only playable URL.
            if providerQualitySnapshot?.lowercased() != "preview",
               audioSeconds.isFinite, audioSeconds > 0, audioSeconds <= 35, track.duration >= 60,
               (self.previewRejects[track.playbackKey]?.count ?? 0) < 3 {
                self.previewRejects[track.playbackKey, default: []].insert(url.absoluteString)
                // 缓存文件被判试听：删条目，避免重播反复命中短片段（复核 P1-2）。
                if url.isFileURL {
                    Task { await MusicCacheManager.shared.removeEntry(forFileURL: url) }
                }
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
                FeedbackCenter.shared.show("音源返回的是试听片段，正在换源重试", kind: .info)
                self.startPlaying(track, indexUnchanged: true, resumeAt: nil, preserveTrackQualityOverride: true,
                                  autoAdvance: self.currentStartWasAutoAdvance)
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
            // The facts/duration awaits above can outlive a track
            // change: a stale settle must not log or toast for a song
            // that is no longer playing (the badge publish above was
            // already generation-guarded).
            guard generation == self.resolveGeneration,
                  self.currentTrack?.playbackKey == track.playbackKey else { return }
            DiagnosticLogStore.shared.append(
                level: (wasDowngraded || cappedDowngrade) ? .warning : .info,
                category: "播放音质",
                message: "\(track.name) → \(usedLabel)\(wasDowngraded ? "（已降级）" : (cappedDowngrade ? "（兼容模式封顶）" : ""))",
                detail: [
                    "歌曲：\(track.name) · \(track.artistNames)",
                    "平台：\(track.source ?? "wy")　来源：\(sourceLabelSnapshot ?? "-")" + platformNote,
                    "播放模式：\(SettingsManager.shared.playbackSourceMode.rawValue)",
                    "所选音质：\(selectionTierSnapshot.displayName)（\(selectionTierSnapshot.lxType)）",
                    "请求档：\(requestedLabel)（\(requestedQuality.lxType)）\(self.qualityCappedForProcessing ? "（兼容模式封顶）" : "")",
                    "解析档（音源返回标签）：\(providerQualitySnapshot ?? "无")",
                    "实测档：\(self.servedQualityMeasuredTier ?? "未测出")",
                    "文件实测：\(factsLine)",
                    "播放链：\(self.activeBackend == .engine ? "engine（AVAudioEngine 解码链）" : (self.qualityCappedForProcessing ? "player（兼容回退）" : "player"))",
                    "文件头实测：\(fileTier ?? "无")",
                    "判定依据：\(shownBasis)",
                    "显示档（实际使用）：\(usedLabel)\(canonicalShown.map { "（\($0)）" } ?? "")",
                    "地址：\(urlHost) · .\(urlExtension)",
                    String(format: "解析耗时：%.2f 秒", resolveSeconds),
                    audioLengthLine,
                ].joined(separator: "\n")
            )
            // Notices compare against resolve-time snapshots, never
            // the live selection: a source downgrade is measured
            // against the requested tier, the processing cap against
            // the selection snapshot. "音质降级时提示" in settings
            // turns both toasts off (the log entry and the menu hint
            // still say it).
            // The compat-fallback cap already toasted at the moment
            // the engine chain failed; the menu hint keeps explaining
            // it here without a second toast.
            let qualityNoticeEnabled = UserDefaults.standard.object(forKey: "moumusic.qualityDowngradeNotice") as? Bool ?? true
            if wasDowngraded, qualityNoticeEnabled {
                FeedbackCenter.shared.show("这首歌没有「\(requestedQuality.displayName)」音源（需歌曲本身提供且账号有对应会员），已按 \(usedLabel) 播放", kind: .info)
            }
#endif
            // The spectrum tap also carries compat-mode processing:
            // attach it only to plain stereo lossy streams (on lossless /
            // hi-res / multichannel audio a tap can leave playback
            // silent). With processing on, the engine chain is playing
            // instead and taps its mixer, so there is no item to splice.
            if let item, let probed, await Self.spectrumTapIsSafe(for: probed),
               let mix = AudioSpectrum.shared.makeAudioMix(for: probed) {
                item.audioMix = mix
            }
#if os(iOS)
            // Processing may have flipped while the probe ran; make
            // sure the playing chain still matches the desired one.
            if generation == self.resolveGeneration {
                self.reconcileProcessingBackend()
            }
#endif
        }

        beginListeningStart(track: track)
#if os(iOS)
        // Playback is live: warm the LX resolve cache for the
        // next two queue entries, sliced after first audio
        // (#138 P8) so the resolve races do not compete
        // with the switch frame; both a manual skip and the
        // 曲末 handoff preparation still find the direct
        // link ready instead of resolving at the switch.
        scheduleTrackChangePreResolves(generation: generation)
#endif

#if os(macOS)
        if let time = stream.durationMs, time > 0 {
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
    @ObservationIgnored private var lastOfficialFailure = ""

    /// Position in the highest-to-lowest quality order (smaller = better); nil for unknown labels.
    private static func qualityRank(_ lxType: String?) -> Int? {
        guard let lxType, let quality = AudioQuality(lxType: lxType) else { return nil }
        return AudioQuality.allCases.firstIndex(of: quality)
    }

    private func resolveOfficialAudio(for track: Track, quality: AudioQuality) async -> OfficialAudio? {
        lastOfficialFailure = ""
        let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        let requestedCandidates = qualityCandidates(startingAt: quality)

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
            // Step down tier by tier: a downgraded answer to a high
            // request (e.g. master answered with 128k) is kept only
            // as the best-so-far fallback while the next lower tiers
            // are still asked — one of them may serve more than the
            // downgraded answer did. Stop once the held tier is at
            // least as good as the next candidate.
            var bestQQ: OfficialAudio?
            for candidate in requestedCandidates {
                if let bestQQ, let bestRank = Self.qualityRank(bestQQ.quality),
                   let candidateRank = Self.qualityRank(candidate.lxType),
                   candidateRank >= bestRank { break }
                let token = qqQualityToken(for: candidate)
                guard attempted.insert(token).inserted else { continue }
                guard let resolved = try? await QQMusicAPI.shared.musicURL(
                        songMid: songMid, mediaMid: mediaMid, quality: token, cookie: cookie
                      ),
                      let actual = AudioQuality(lxType: resolved.quality) else {
                    DiagnosticLogStore.shared.append(
                        level: .warning, category: "QQ 音乐",
                        message: "取流 \(token) 失败",
                        detail: "《\(track.name)》请求档=\(candidate.lxType) 结果=无可用地址或返回档位不可识别，继续逐档下探"
                    )
                    continue
                }
                let audio = OfficialAudio(
                    url: resolved.url,
                    quality: actual.lxType,
                    sourceLabel: "QQ 音乐官方账号音源"
                )
                let satisfied = (Self.qualityRank(actual.lxType) ?? .max)
                    <= (Self.qualityRank(candidate.lxType) ?? .max)
                DiagnosticLogStore.shared.append(
                    level: satisfied ? .info : .warning, category: "QQ 音乐",
                    message: "取流 \(token) → \(actual.lxType)",
                    detail: "《\(track.name)》请求档=\(candidate.lxType) 返回档=\(actual.lxType) 结果=\(satisfied ? "命中" : "降级返回，保留为兜底并继续逐档下探")"
                )
                if satisfied { return audio }
                if bestQQ == nil
                    || (Self.qualityRank(audio.quality) ?? .max) < (Self.qualityRank(bestQQ?.quality) ?? .max) {
                    bestQQ = audio
                }
            }
            if let bestQQ { return bestQQ }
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
            "atmos", "immersive", "jyeffect", "dolby", "dolby-atmos", "dolbyatmos",
            "surround", "spatial", "spatial-audio", "sky",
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

    /// 无损 / 高解析 / 多声道音质无法稳定挂音频 tap。引擎链正常时不
    /// 需要降档；只有引擎链失败回退兼容模式时，才用它判定是否把
    /// 请求封顶到可挂 tap 的 320k。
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
        // Streamed MP3s routinely report an estimated data rate of 0
        // (no sample table to estimate from). "Could not measure" is
        // not "128k": return nil so the caller falls back to the
        // file-header probe and then to the source's own label. Only
        // a positively measured lower bitrate downgrades the label.
        guard facts.bitrate > 0 else { return nil }
        return facts.bitrate >= 224_000 ? "320k" : "128k"
    }

    /// Lyrics of the same song from the platform that actually served the
    /// audio (its cut can differ in length). Replaces the displayed lyrics
    /// with the served platform's version, parsed by MeloX's parser.
    private func realignLyrics(for track: Track, servedPlatform: String, generation: Int) async {
#if os(iOS)
        // A concrete MeloX source preference is the user's explicit choice;
        // aligning to the served platform must not override it.
        guard AppSettings.shared.lyricsSourcePreference == .automatic,
              let matched = await LXCatalogService.matchingTrack(track, on: servedPlatform),
              let native = try? await LXCatalogService.nativeLyrics(for: matched) else { return }
        let lines = EchoPlatformLyricsFallback.parse(native: native)
        guard !lines.isEmpty, !Task.isCancelled, generation == resolveGeneration,
              currentTrack?.playbackKey == track.playbackKey else { return }
        lyricsStore.publishExternal(
            lines: lines, plainText: nil, source: .echoPlatform,
            songID: lyricsStore.songID ?? 0)
        updateSystemLyric()
        writeLyricsSidecarIfCached(track: track, lines: lines)
        DiagnosticLogStore.shared.append(level: .info, category: "歌词", message: "\(track.name)：歌词改用 \(servedPlatform) 平台的版本",
                                         detail: "音频取自 \(servedPlatform)，与歌曲自身平台的版本时长不同，歌词按实际播放的版本对齐。")
#endif
    }

    private static func tierFromURL(_ url: URL) -> String? {
        let guess = QQMusicAPI.quality(forFilename: url.lastPathComponent)
        if guess != "unknown", guess != "192k" { return guess }
        return url.pathExtension.lowercased() == "flac" ? "flac" : nil
    }

    /// Reloads lyrics for the current track (lyric source preference or
    /// custom source changed in settings).
    func reloadLyrics() {
        guard let track = currentTrack else { return }
        lyricsTask?.cancel()
        let generation = resolveGeneration
        lyricsTask = Task { [weak self] in
            await self?.loadLyrics(for: track, generation: generation)
        }
    }

    /// MeloX lyric loading: resolve the NetEase id MeloX's sources key on,
    /// run MeloX's own source race (NetEase / AMLL TTML / QQ Music /
    /// custom source, ranked by MeloX's merger), and only when that finds
    /// nothing fall back to Echo's platform supply (LX scripts and
    /// catalogues), parsed by MeloX's parser.
    private func loadLyrics(for track: Track, generation: Int) async {
        guard generation == resolveGeneration else { return }
        let requestID = UUID()
        lyricsRequestID = requestID
        let sourceKey = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
        var neteaseID: Int? = ["wy", "netease", "163", ""].contains(sourceKey) ? track.id : nil
        if neteaseID == nil {
            neteaseID = try? await NeteaseAPI.matchingSong(for: track, requireDuration: false)?.id
        }
        guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID,
              currentTrack?.playbackKey == track.playbackKey else { return }
        resolvedNeteaseLyricID = neteaseID
        let song = Song(track: track, neteaseID: neteaseID)
        await lyricsStore.load(for: song)
        guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID,
              currentTrack?.playbackKey == track.playbackKey else { return }
        updateSystemLyric()
        #if os(iOS)
        fetchLyricArtwork(for: track)
        writeLyricsSidecarIfCached(track: track, lines: lyricsStore.lyrics)
        #endif
        guard lyricsStore.lyrics.isEmpty, lyricsStore.plainText == nil else { return }
        let fallback = await EchoPlatformLyricsFallback.lines(for: track)
        guard !Task.isCancelled, generation == resolveGeneration, requestID == lyricsRequestID,
              currentTrack?.playbackKey == track.playbackKey, !fallback.isEmpty else { return }
        lyricsStore.publishExternal(
            lines: fallback, plainText: nil, source: .echoPlatform, songID: song.id)
        updateSystemLyric()
        #if os(iOS)
        writeLyricsSidecarIfCached(track: track, lines: fallback)
        #endif
        DiagnosticLogStore.shared.append(
            level: .info, category: "歌词", message: "平台歌词兜底",
            detail: "\(track.name) · 来源 \(track.source ?? "wy") · \(fallback.count) 行")
    }

#if os(iOS)
    /// Persists the landed lyrics as the `.lrc` sidecar
    /// next to the track's cached audio, so the score
    /// compiler's offline paths (echo throw, vocal
    /// exchange) can read the words from disk. No cache
    /// file, no sidecar — the in-memory timing the
    /// planner uses is unaffected either way.
    private func writeLyricsSidecarIfCached(track: Track, lines: [LyricLine]) {
        guard !lines.isEmpty else { return }
        let key = track.playbackKey
        Task.detached(priority: .utility) {
            guard let file = await MusicCacheManager.shared.anyCachedFileURL(
                playbackKey: key) else { return }
            LyricsSidecar.write(lines: lines, for: file)
        }
    }
#endif

    // MARK: - Scrobble

#if os(iOS)
    /// NetEase scrobble target for a playing track: the NetEase song id
    /// plus its album id (the sourceId fallback). Non-NetEase tracks
    /// (LX-resolved or aggregate playback) resolve through the same
    /// metadata match used for lyrics, so they still scrobble.
    private func neteaseScrobbleTarget(
        for track: Track
    ) async -> (trackID: Int, albumID: Int)? {
        if (track.source ?? track.sourceMetadata["source"] ?? "wy") == "wy" {
            return (trackID: track.id, albumID: track.album.id)
        }
        let matched = try? await NeteaseAPI.matchingSong(
            for: track, limit: 12, requireDuration: false
        )
        guard let matched else { return nil }
        return (trackID: matched.id, albumID: matched.album.id)
    }


#endif

    /// Pause/background settle: report the not-yet-reported segment as an
    /// `interrupt` play event but keep the session open, so resuming
    /// continues the same session (no duplicate startplay, no lost tail
    /// if the app is killed while paused).
    private func settlePausedListeningSession() {
        guard !isPlaying, currentTrack != nil, !scrobbled else { return }
        scrobbleIfNeeded(completed: false, final: false)
    }

    private func resetListeningSession() {
        scrobbled = false
        startScrobbled = false
        listeningSeconds = 0
        listeningAnchor = nil
        listeningReportedSeconds = 0
    }

    private func updateListeningTime() {
        let now = ProcessInfo.processInfo.systemUptime
        if let anchor = listeningAnchor {
            listeningSeconds += max(0, now - anchor)
        }
        listeningAnchor = !scrobbled && isPlaying && !seekInFlight
            && backendIsRenderingAudio ? now : nil
    }

    private func beginListeningStart(track: Track) {
        guard !startScrobbled else { return }
        guard AccountStore.shared.isLoggedIn else {
            ListeningSyncStore.shared.markSignedOut()
            return
        }
        startScrobbled = true
        let queueSourceID = source.sourceID
        let previousFinish = listeningFinishTask
        let previousStart = listeningStartTask
        listeningStartTask = Task { [weak self] in
            await previousFinish?.value
            _ = await previousStart?.value
            // 切歌分片（#138 P8）：打卡开始延后到出声
            // 后分片执行；与上一首收尾的链式顺序
            // （先收尾、后开始）与上报内容不变。
            try? await Task.sleep(for: TrackChangeSlice.scrobbleStart)
            guard !Task.isCancelled else { return nil }
#if os(iOS)
            guard let target = await self?.neteaseScrobbleTarget(for: track) else {
                return nil
            }
            let trackID = target.trackID
            // Queue source first; album id as the fallback so search,
            // single-song and FM playback never report sourceId 0.
            let sourceID = queueSourceID > 0 ? queueSourceID : target.albumID
#else
            let trackID = track.id
            let sourceID = queueSourceID > 0 ? queueSourceID : track.album.id
#endif
            // A transport failure may follow a successful server write; do not retry.
            _ = await NeteaseAPI.scrobbleStart(trackID: trackID, sourceID: sourceID)
            // Carry the resolved pair so a later finish never reads a
            // sourceID that a track change has already reset.
            let resolved: (trackID: Int, sourceID: Int) = (
                trackID: trackID, sourceID: sourceID)
            return resolved
        }
    }

    private func syncListeningFinish(seconds: Int, interrupted: Bool) {
        guard startScrobbled, let startTask = listeningStartTask else { return }
#if os(iOS)
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ListeningFinish", expirationHandler: nil)
#endif
        listeningFinishTask = Task { [weak self] in
#if os(iOS)
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
#endif
            guard let resolved = await startTask.value else {
                ListeningSyncStore.shared.recordFailure()
                return
            }
            // 切歌分片（#138 P8）：打卡收尾的网络上报
            // 延后分片执行（后台任务断言已同步取得、
            // 睡眠期间保持）；段捕获、待补队列与重试
            // 口径不变，只改上报时机。
            try? await Task.sleep(for: TrackChangeSlice.scrobbleFinish)
            guard AccountStore.shared.isLoggedIn else {
                ListeningSyncStore.shared.markSignedOut()
                return
            }
            let trackID = resolved.trackID
            let sourceID = resolved.sourceID
            // Flush segments left over from earlier failures first;
            // each gets one attempt here and stays queued on failure.
            let pending: [(
                trackID: Int, sourceID: Int, seconds: Int, interrupted: Bool
            )] = await MainActor.run {
                self?.takePendingScrobbleSegments() ?? []
            }
            for segment in pending {
                let flushed = await NeteaseAPI.scrobbleFinish(
                    trackID: segment.trackID, sourceID: segment.sourceID,
                    seconds: segment.seconds, interrupted: segment.interrupted)
                if flushed {
                    ListeningSyncStore.shared.record(seconds: segment.seconds)
                } else {
                    await MainActor.run {
                        self?.queuePendingScrobbleSegment(segment)
                    }
                }
            }
            var accepted = await NeteaseAPI.scrobbleFinish(
                trackID: trackID, sourceID: sourceID,
                seconds: seconds, interrupted: interrupted)
            if !accepted {
                // One silent retry; the diagnostic log carries both
                // attempts. No user-facing toast for a stats sync.
                try? await Task.sleep(for: .seconds(3))
                if AccountStore.shared.isLoggedIn {
                    accepted = await NeteaseAPI.scrobbleFinish(
                        trackID: trackID, sourceID: sourceID,
                        seconds: seconds, interrupted: interrupted)
                }
            }
            if accepted {
                ListeningSyncStore.shared.record(seconds: seconds)
                if let uid = AccountStore.shared.profile?.userId {
                    await ListeningSyncStore.shared.refreshRemoteRecords(uid: uid)
                }
            } else {
                ListeningSyncStore.shared.recordFailure()
                let failedSegment: (
                    trackID: Int, sourceID: Int, seconds: Int, interrupted: Bool
                ) = (
                    trackID: trackID, sourceID: sourceID,
                    seconds: seconds, interrupted: interrupted)
                await MainActor.run {
                    self?.queuePendingScrobbleSegment(failedSegment)
                }
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "网易云时长",
                    message: "听歌时长上报重试后仍未确认，已排队待补报",
                    detail: "trackID=\(trackID) sourceId=\(sourceID) seconds=\(seconds) interrupted=\(interrupted)")
            }
        }
    }

    private func takePendingScrobbleSegments() -> [(
        trackID: Int, sourceID: Int, seconds: Int, interrupted: Bool
    )] {
        let segments = pendingScrobbleSegments
        pendingScrobbleSegments = []
        return segments
    }

    private func queuePendingScrobbleSegment(
        _ segment: (trackID: Int, sourceID: Int, seconds: Int, interrupted: Bool)
    ) {
        pendingScrobbleSegments.append(segment)
        if pendingScrobbleSegments.count > 20 {
            pendingScrobbleSegments.removeFirst(
                pendingScrobbleSegments.count - 20)
        }
    }

    /// Reports the not-yet-reported listening segment. `completed` marks
    /// a natural track end (`playend`); skips and pauses report the
    /// actual elapsed segment as `interrupt`, matching the official
    /// client. `final` closes the session (track end / track change);
    /// pause settles keep it open for resume.
    private func scrobbleIfNeeded(completed: Bool, final: Bool = true) {
        updateListeningTime()
        guard let track = currentTrack, !scrobbled else { return }
        let played = Int(listeningSeconds)
        let total = Int(duration.rounded())
        // 实际收听累计仍以当前媒体长度为上限，避免重复定位造成超长上报。
        let mediaSeconds: TimeInterval = {
            #if os(iOS)
            if activeBackend == .engine { return enginePlayer?.duration ?? 0 }
            #endif
            return engine.currentItem?.duration.seconds ?? 0
        }()
        let cap = mediaSeconds.isFinite && mediaSeconds > 1 ? mediaSeconds : duration
        let cappedPlayed: Int
        if cap > 0 {
            let ceiling = Int(cap.rounded())
            cappedPlayed = min(played, ceiling)
        } else {
            cappedPlayed = played
        }
        let segment = cappedPlayed - listeningReportedSeconds
        // 误触级短听不报；播完的尾段哪怕只有几秒也如实上报。
        let minimumSegment = completed ? 1 : 5
        guard segment >= minimumSegment, cappedPlayed < 3 * 3600 else {
            if final { scrobbled = true }
            return
        }
        // 把「曲库时长 / 实际音频时长 / 上报秒数」写进日志：用户反馈
        // 「时长没加」时，可以直接看出是媒体只有 30 秒还是上报被拒。
        DiagnosticLogStore.shared.append(
            level: .info, category: "网易云时长",
            message: "准备上报《\(track.name)》\(segment) 秒",
            detail: [
                "已播放：\(played) 秒",
                "本段上报：\(segment) 秒（此前已报 \(listeningReportedSeconds) 秒）",
                "曲库时长：\(total) 秒",
                String(format: "实际音频：%.1f 秒", mediaSeconds),
                "是否播完：\(completed ? "是" : "否")",
                "歌曲平台：\(track.source ?? "wy")",
            ].joined(separator: "\n")
        )
        listeningReportedSeconds += segment
        if final {
            scrobbled = true
            listeningAnchor = nil
        }
        syncListeningFinish(seconds: segment, interrupted: !completed)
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
                FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
            }
        }
    }

    // CarPlay uses the same context resolver as the in-app queue. Keeping this
    // internal avoids a second playback pipeline while leaving the method out
    // of the public package API.
    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        // #137 C10：LX 上下文按平台重载（调用既有
        // LXCatalogService，不动各平台接口实现）；
        // source 保持 .none——PlaySource 的数值 id
        // 只服务网易云听歌上报，LX 曲目不冒充。
        if let platformRaw = context.platform,
           let platform = LXCatalogPlatform(rawValue: platformRaw),
           platform != .wy {
            switch context.kind {
            case .playlist:
                guard let providerID = context.providerID else { return nil }
                let detail = try await LXCatalogService.playlistDetail(
                    source: platform, id: providerID)
                return (detail.tracks, .none)
            case .album:
                let tracks = try await LXCatalogService.albumTracks(
                    source: platform, albumID: context.providerID,
                    name: context.name, artistName: context.artistName ?? "")
                return (tracks, .none)
            default:
                return nil
            }
        }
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

    private struct PersistedState: Codable, Sendable {
        var queue: [Track]
        var currentID: Int?
        var currentKey: String?
        var repeatMode: String
        var shuffle: Bool
        /// Effective order (queue indices), current position in
        /// it, and pending play-next entries. Optional so state
        /// files from before the index-based queue still decode;
        /// restore rebuilds the order when they are absent.
        var effectiveOrder: [Int]? = nil
        var currentPosition: Int? = nil
        var playNextIndices: [Int]? = nil
        /// Optional so state files written before recents existed still decode.
        var recentContexts: [PlayContext]?
        var recentTracks: [Track]?
        var currentTime: TimeInterval?
    }

    /// Lightweight per-second position record. The full state snapshot
    /// encodes up to 1000 tracks off-actor every 5 s, so a force-quit
    /// can restore a position several seconds stale (or lose the
    /// in-flight write entirely). This tiny file is written
    /// synchronously every second while playing and wins over the
    /// snapshot's `currentTime` when it names the restored track.
    private struct PersistedPosition: Codable, Sendable {
        var key: String
        var time: TimeInterval
        var at: TimeInterval
    }

    /// 冷启动单曲快照：只存当前曲目一首，冷启动时同步解码
    /// 赋值，让 currentTrack 在首帧前就绪——迷你栏首帧即挂载
    /// （不再等后台解码完整队列后迟到挂载、偶发不出现），
    /// zoom 源也随之在场。进度仍以每秒位置文件为准（更新鲜），
    /// 快照里的 time 只作位置文件缺失时的兜底。
    private struct PersistedLastTrack: Codable, Sendable {
        var track: Track
        var time: TimeInterval
        var at: TimeInterval
    }

    /// 位置落盘的串行后台队列（性能治理，审计 #8）：每秒
    /// tick 的编码+原子写移出主线程；暂停/切歌/进后台/
    /// seek 落地等即时保存点仍同步写，恢复语义不变。
    private static let positionPersistQueue = DispatchQueue(
        label: "moumusic.player.position-persist", qos: .utility)

    /// 完整状态落盘的串行后台队列：与签名跳过配套，
    /// 保证多次 persistState 的编码+原子写按调用序落地，
    /// 旧写不会盖掉新写后被签名跳过而粘滞。
    private static let statePersistQueue = DispatchQueue(
        label: "moumusic.player.state-persist", qos: .utility)

    private func persistPosition(_ value: TimeInterval, synchronous: Bool = true) {
        guard let track = currentTrack, value.isFinite, value >= 0 else { return }
        // 曲目变化时同步刷新单曲快照（冷启动同步恢复用）；
        // 同曲每秒落盘不重复写。
        if lastSnapshotKey != track.playbackKey {
            persistLastTrackSnapshot(track: track, time: value)
        }
        lastPositionPersistAt = Date()
        let record = PersistedPosition(
            key: track.playbackKey,
            time: value,
            at: Date().timeIntervalSince1970
        )
        let url = Self.positionFileURL
        if synchronous {
            // 同步点也走同一串行队列并等它落地：与在途的
            // tick 异步写保持先后序，旧位置不会盖掉新位置。
            Self.positionPersistQueue.sync {
                guard let data = try? JSONEncoder().encode(record) else { return }
                try? data.write(to: url, options: .atomic)
            }
        } else {
            Self.positionPersistQueue.async {
                guard let data = try? JSONEncoder().encode(record) else { return }
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// 落盘路径只算一次：此前计算属性每次访问都执行
    /// createDirectory，每秒落盘路径上多一次目录操作。
    private static let supportDirectoryURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support
    }()

    private static let positionFileURL: URL =
        supportDirectoryURL.appendingPathComponent("player-position.json")

    private static let lastTrackFileURL: URL =
        supportDirectoryURL.appendingPathComponent("player-last-track.json")

    /// 同步写单曲快照（编码一首歌的开销可忽略）：完整状态
    /// 落盘与曲目变化时都走这里，保证冷启动同步恢复读到的
    /// 永远是最近一首。
    private func persistLastTrackSnapshot(track: Track, time: TimeInterval) {
        lastSnapshotKey = track.playbackKey
        let snapshot = PersistedLastTrack(
            track: track,
            time: time,
            at: Date().timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: Self.lastTrackFileURL, options: .atomic)
    }

    private func persistState() {
        // Skip the full encode when nothing the snapshot
        // carries has changed: queue identity/order, playback
        // modes, recents, and progress in 30-second buckets
        // (exact position lives in the position file, which
        // restore prefers). Hashing 1000 playback keys costs
        // far less than JSON-encoding 1000 tracks plus an
        // atomic write every few seconds.
        var hasher = Hasher()
        hasher.combine(queue.count)
        for track in queue.prefix(1000) {
            hasher.combine(track.playbackKey)
            hasher.combine(track.durationMS)
        }
        hasher.combine(currentTrack?.playbackKey)
        hasher.combine(currentIndex)
        hasher.combine(repeatMode.rawValue)
        hasher.combine(shuffleEnabled)
        hasher.combine(effectiveOrder)
        hasher.combine(playNextIndices)
        hasher.combine(recentContexts.count)
        for context in recentContexts { hasher.combine(context) }
        hasher.combine(recentTracks.count)
        for track in recentTracks {
            hasher.combine(track.playbackKey)
            hasher.combine(track.durationMS)
        }
        hasher.combine(Int(progress / 30))
        let signature = hasher.finalize()
        guard signature != lastPersistedStateSignature else { return }
        lastPersistedStateSignature = signature

        // 单曲快照与完整状态同批落盘：完整状态后台编码期间
        // 被强杀时，快照已是最新一首，冷启动仍能恢复。
        if let track = currentTrack {
            persistLastTrackSnapshot(track: track, time: progress)
        }
        let state = PersistedState(
            queue: Array(queue.prefix(1000)),
            currentID: currentTrack?.id,
            currentKey: currentTrack?.playbackKey,
            repeatMode: repeatMode.rawValue,
            shuffle: shuffleEnabled,
            effectiveOrder: effectiveOrder,
            currentPosition: currentIndex >= 0 ? currentIndex : nil,
            playNextIndices: playNextIndices,
            recentContexts: recentContexts,
            recentTracks: recentTracks,
            currentTime: progress
        )
        // Encode off the main actor too: the queue can hold 1000 tracks,
        // and encoding it synchronously on the track-change path is a
        // visible hitch. The snapshot is a Sendable value copy.
        // Writes ride a serial queue so they land in call order:
        // with the signature skip above, an out-of-order older
        // write landing last would otherwise stick.
        let url = Self.stateFileURL
        Self.statePersistQueue.async {
            guard let data = try? JSONEncoder().encode(state) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 冷启动续播恢复（#90 重做，单开关口径）：先同步应用
    /// 单曲快照（首帧前 currentTrack 就绪，迷你栏首帧即挂载、
    /// zoom 源在场），再后台解码完整状态（队列可达 1000 首）
    /// 合并队列/下标/最近播放，最后按合并后的唯一开关
    /// 「启动时自动播放上次歌曲」（resumePlaybackPosition）
    /// 决定是否自动从落盘进度起播。旧实现只有后台解码一条
    /// 路：currentTrack 迟到赋值让迷你栏偶发不出现、主窗口
    /// 的一次性自动播放检查也常在恢复前跑完而失效。
    private func restoreState() {
        // 快照状态通常已在 init 内应用；这里补系统面副作用
        // （init 阶段不触碰远程命令中心）。init 未应用时
        // （如快照在 init 后才落盘的边缘情形）先补状态。
        if launchSnapshotKey == nil {
            applyLaunchSnapshotState()
        }
        if let track = currentTrack, launchSnapshotKey == track.playbackKey {
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
            Task {
                await loadLyrics(for: track, generation: resolveGeneration)
            }
        }
        let stateURL = Self.stateFileURL
        let positionURL = Self.positionFileURL
        Task.detached(priority: .userInitiated) { [weak self] in
            let state = (try? Data(contentsOf: stateURL)).flatMap {
                try? JSONDecoder().decode(PersistedState.self, from: $0)
            }
            let position = (try? Data(contentsOf: positionURL)).flatMap {
                try? JSONDecoder().decode(PersistedPosition.self, from: $0)
            }
            await MainActor.run {
                self?.finishLaunchRestore(state: state, position: position)
            }
        }
    }

    /// 同步应用单曲快照的纯状态部分：只解码一首歌，开销可
    /// 忽略，在 init 内完成，首帧渲染前 currentTrack 已就绪
    /// （迷你栏首帧即挂载、zoom 源在场）。进度取每秒位置
    /// 文件（更新鲜），快照 time 兜底；两者同受续播开关与
    /// 曲末守卫约束（见 restoredResumeTime）。不触碰任何
    /// 系统媒体服务——Now Playing 元数据与歌词加载由
    /// restoreState 在 startRuntime 阶段补上。
    private func applyLaunchSnapshotState() {
        guard let data = try? Data(contentsOf: Self.lastTrackFileURL),
              let snapshot = try? JSONDecoder().decode(PersistedLastTrack.self, from: data)
        else { return }
        let position = (try? Data(contentsOf: Self.positionFileURL)).flatMap {
            try? JSONDecoder().decode(PersistedPosition.self, from: $0)
        }
        let track = snapshot.track
        currentTrack = track
        duration = track.duration
        let resume = restoredResumeTime(track: track, position: position,
                                        fallbackTime: snapshot.time)
        progress = resume
        pendingSeek = resume > 0 ? resume : nil
        launchSnapshotKey = track.playbackKey
        lastSnapshotKey = track.playbackKey
    }

    /// 恢复进度口径（快照与完整恢复共用）：开关关则不恢复
    /// 进度；开关开取位置文件（命名本曲时）否则兜底值；
    /// 上次已听到结尾的进度不再恢复（否则重开停在末尾，
    /// 看起来像记住了上上次的进度）。
    private func restoredResumeTime(track: Track, position: PersistedPosition?,
                                    fallbackTime: TimeInterval) -> TimeInterval {
        let positionFileTime = position.flatMap { record in
            record.key == track.playbackKey ? record.time : nil
        }
        let savedTime = SettingsManager.shared.resumePlaybackPosition
            ? max(0, positionFileTime ?? fallbackTime)
            : 0
        let trackDuration = track.duration
        return (savedTime > 1 && (trackDuration <= 0 || savedTime < trackDuration - 3))
            ? savedTime : 0
    }

    /// 后台完整恢复落定：合并队列/下标/最近播放，随后按
    /// 唯一开关自动起播。用户已抢先播放时全程让路（不覆盖
    /// 正在播的状态、不自动起播）；快照先行赋值不算抢先，
    /// 队列围绕快照曲目合并。
    private func finishLaunchRestore(state: PersistedState?, position: PersistedPosition?) {
        defer {
            launchRestoreSettled = true
            StartupTiming.mark("续播状态恢复完成")
        }
        guard !isPlaying, !backendHasItem else { return }
        if let current = currentTrack, launchSnapshotKey != current.playbackKey {
            return
        }
        guard let state else {
            // 完整状态缺失/解码失败：快照曲目单曲成队保底，
            // 迷你栏与自动起播仍可用（切歌等队列功能降级）。
            if let track = currentTrack, queue.isEmpty {
                queue = [track]
                effectiveOrder = [0]
                playNextIndices = []
                currentIndex = 0
            }
            autoplayAfterLaunchRestoreIfNeeded()
            return
        }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        if recentContexts.isEmpty, recentTracks.isEmpty {
            recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
            recentTracks = Array((state.recentTracks ?? []).prefix(Self.recentTracksLimit))
        }
        guard !state.queue.isEmpty else {
            if let track = currentTrack, queue.isEmpty {
                queue = [track]
                effectiveOrder = [0]
                playNextIndices = []
                currentIndex = 0
            }
            autoplayAfterLaunchRestoreIfNeeded()
            return
        }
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
        pendingCycleOrder = nil
        // Restore the saved effective order when it is still a
        // permutation of the restored queue; older state files
        // (and truncated queues) rebuild it around the current
        // song instead.
        let savedOrder = state.effectiveOrder
        let orderIsValid = savedOrder.map {
            $0.count == queue.count && Set($0) == Set(queue.indices)
        } ?? false
        let restoredQueueIndex = state.currentKey.flatMap { key in
            queue.firstIndex { $0.playbackKey == key }
        } ?? state.currentID.flatMap { id in
            queue.firstIndex { $0.id == id }
        }
        if orderIsValid, let savedOrder {
            effectiveOrder = savedOrder
            playNextIndices = (state.playNextIndices ?? []).filter {
                queue.indices.contains($0)
            }
        } else {
            playNextIndices = []
            if shuffleEnabled {
                if let restoredQueueIndex {
                    var rest = queue.indices.filter { $0 != restoredQueueIndex }
                    rest.shuffle()
                    effectiveOrder = [restoredQueueIndex] + rest
                } else {
                    effectiveOrder = Array(queue.indices).shuffled()
                }
            } else {
                effectiveOrder = Array(queue.indices)
            }
        }
        let restoredPosition: Int? = {
            if orderIsValid, let savedPosition = state.currentPosition,
               effectiveOrder.indices.contains(savedPosition),
               state.currentKey == nil
                || queue[effectiveOrder[savedPosition]].playbackKey == state.currentKey {
                return savedPosition
            }
            return restoredQueueIndex.flatMap { queueIndex in
                effectiveOrder.firstIndex(of: queueIndex)
            }
        }()
        if let idx = restoredPosition {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            let resume = restoredResumeTime(track: activeQueue[idx], position: position,
                                            fallbackTime: state.currentTime ?? 0)
            progress = resume
            pendingSeek = resume > 0 ? resume : nil
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration)
            let restoredTrack = activeQueue[idx]
            Task {
                await loadLyrics(for: restoredTrack, generation: resolveGeneration)
            }
        } else if let track = currentTrack {
            // 状态队列里找不到快照曲目（队列已被改写）：快照
            // 曲目单曲成队保底，不丢当前曲。
            queue = [track]
            effectiveOrder = [0]
            playNextIndices = []
            currentIndex = 0
        }
        autoplayAfterLaunchRestoreIfNeeded()
    }

    /// 合并后唯一开关的自动起播：开关开时进入软件即自动
    /// 从上次落盘进度继续播（pendingSeek 已按开关与曲末
    /// 守卫算好，startPlaying 的恢复分支先 seek 落地再
    /// 放声，音画同步口径不变）；开关关不自动播，手动
    /// 点播从头开始。用户已发起解析/播放时不重复起播。
    private func autoplayAfterLaunchRestoreIfNeeded() {
        guard SettingsManager.shared.resumePlaybackPosition,
              !isPlaying, !backendHasItem, resolveTask == nil,
              let track = currentTrack else { return }
        startRuntime()
        startPlaying(track, indexUnchanged: true, resumeAt: pendingSeek,
                     preserveTrackQualityOverride: true)
    }

    private static let stateFileURL: URL =
        supportDirectoryURL.appendingPathComponent("player-state.json")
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

// Echo integration glue: MeloX-facing PlayerStore backed by Echo's
// PlayerService. MeloX lyric views observe `progress` with onChange and
// read `estimatedProgress()` for karaoke timing, so the published values
// are mirrored into stored properties via Combine instead of computed
// passthroughs (computed properties would not fire Observation changes).
//
// Integration contract (provided by the Echo integration layer on
// PlayerService): `@Published var resolvedNeteaseLyricID: Int?` and
// `@Published var lyricSeekRevision: Int`.
import Combine
import Foundation
import Observation

@MainActor
@Observable
final class PlayerStore {
    private(set) var isPlaying = false
    /// Playback loading state (MeloX semantics), mirrored from
    /// PlayerService.isBuffering.
    private(set) var isLoading = false
    private(set) var progress: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var currentSong: Song?
    private(set) var seekRevision = 0

    @ObservationIgnored
    private let service: PlayerService

    @ObservationIgnored
    private var cancellables: Set<AnyCancellable> = []

    init(service: PlayerService) {
        self.service = service
        isPlaying = service.isPlaying
        isLoading = service.isBuffering
        progress = service.clock.progress
        duration = service.duration
        seekRevision = service.lyricSeekRevision
        currentSong = Self.makeSong(
            track: service.currentTrack,
            neteaseID: service.resolvedNeteaseLyricID
        )

        service.clock.$progress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.progress = value
                }
            }
            .store(in: &cancellables)

        service.$isPlaying
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.isPlaying = value
                }
            }
            .store(in: &cancellables)

        service.$isBuffering
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.isLoading = value
                }
            }
            .store(in: &cancellables)

        service.$duration
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.duration = value
                }
            }
            .store(in: &cancellables)

        service.$lyricSeekRevision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                MainActor.assumeIsolated {
                    self?.seekRevision = value
                }
            }
            .store(in: &cancellables)

        service.$currentTrack
            .combineLatest(service.$resolvedNeteaseLyricID)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] track, neteaseID in
                MainActor.assumeIsolated {
                    self?.currentSong = Self.makeSong(
                        track: track,
                        neteaseID: neteaseID
                    )
                }
            }
            .store(in: &cancellables)
    }

    /// Current wall-clock date. MeloX lyric views read `Date.now` /
    /// `ContinuousClock.now` directly; this mirrors the contract name.
    var now: Date { .now }

    func estimatedProgress(at date: Date = Date()) -> TimeInterval {
        // karaokeTime is the engine's live lyric time basis (scrub
        // preview / seek target / engine position). A caller-supplied
        // future date (e.g. a TimelineView context date) projects
        // forward from it while playing.
        var projected = service.karaokeTime
        if isPlaying {
            projected += max(date.timeIntervalSinceNow, 0)
        }
        let clamped = max(projected, 0)
        let limit = playbackDurationLimit
        guard limit.isFinite, limit > 0 else { return clamped }
        return min(clamped, limit)
    }

    func seek(to seconds: TimeInterval) {
        service.seek(to: seconds)
    }

    func togglePlayback() {
        service.togglePlayPause()
    }

    // MARK: - System-lyrics preference application
    //
    // MeloX's PlayerStore forwards each settings change to its
    // NowPlaying session / Live Activity / notification updaters.
    // Echo's equivalents live on PlayerService
    // (`refreshSystemLyricSurfaces()` re-pushes the Live Activity and
    // notification surfaces and rebuilds the lock-screen metadata;
    // both controllers dedupe unchanged publications) and on
    // NowPlayingManager (lock-screen artwork mode).

    func applySystemNowPlayingLyricsPreference() {
        #if os(iOS)
        service.refreshSystemLyricSurfaces()
        #endif
    }

    func applyLockScreenArtworkPreference() {
        #if os(iOS)
        // Echo drives the full-screen lock-screen artwork from
        // SettingsManager.lockScreenImmersiveArtwork, whose didSet
        // rebuilds the artwork via
        // NowPlayingManager.applyImmersiveSettingNow(). Mirror the
        // MeloX toggle into it.
        SettingsManager.shared.lockScreenImmersiveArtwork =
            AppSettings.shared.lockScreenFullScreenArtworkEnabled
        #endif
    }

    func applyLyricsLiveActivityPreference() {
        #if os(iOS)
        service.refreshSystemLyricSurfaces()
        #endif
    }

    func applyLyricsNotificationPreference() {
        #if os(iOS)
        service.refreshSystemLyricSurfaces()
        #endif
    }

    func refreshLyricsNotification() {
        #if os(iOS)
        service.refreshSystemLyricSurfaces()
        #endif
    }

    func presentLyricsNotificationPreview() {
        #if os(iOS)
        service.lyricsNotificationController.presentPreview(
            song: currentSong,
            lyrics: service.lyricsStore.lyrics,
            highlightedID: service.highlightedLyricID,
            settings: AppSettings.shared
        )
        #endif
    }

    private var playbackDurationLimit: TimeInterval {
        if duration.isFinite, duration > 0 {
            return duration
        }
        return TimeInterval(currentSong?.durationMS ?? 0) / 1_000
    }

    private static func makeSong(track: Track?, neteaseID: Int?) -> Song? {
        track.map { Song(track: $0, neteaseID: neteaseID) }
    }
}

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
#if os(iOS)
import UIKit
#endif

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
    /// Beat timeline for the current song, feeding the flowing
    /// light backdrop's rhythmic vignette. Nil until
    /// `analyzeCurrentSongBeats()` lands a result for the
    /// current track.
    private(set) var currentBeatTimeline: PlaybackBeatTimeline?

    @ObservationIgnored
    private var beatAnalysisGeneration = 0
    @ObservationIgnored
    private var isAnalyzingBeats = false
    @ObservationIgnored
    private var analyzedBeatSongKey: String?
    @ObservationIgnored
    private var beatTrackKey: String?
    @ObservationIgnored
    private var beatTask: Task<PlaybackBeatTimeline?, Error>?
    @ObservationIgnored
    private var beatBackgroundObserver: NSObjectProtocol?

    @ObservationIgnored
    private let service: PlayerService

    /// Echo seam: 当前 Track 本体（歌词海报分享按歌曲平台
    /// 生成官方链接时用；Song 不带平台信息）。
    var currentTrack: Track? { service.currentTrack }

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
        beatTrackKey = service.currentTrack?.playbackKey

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
                    guard let self else { return }
                    self.currentSong = Self.makeSong(
                        track: track,
                        neteaseID: neteaseID
                    )
                    // A new track invalidates the old beat
                    // timeline; bumping the generation also
                    // discards any analysis still in flight for
                    // the previous song.
                    if track?.playbackKey != self.beatTrackKey {
                        self.beatTrackKey = track?.playbackKey
                        self.resetBeatAnalysis()
                    }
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

    /// Engine playback rate, read at synchronize time so the
    /// lyric surface projects between host samples at the real
    /// rate instead of assuming 1×. Computed passthrough: the
    /// surface re-reads it on every update, and progress
    /// publications drive those updates.
    var playbackRate: Double { Double(service.playbackRate) }

    func seek(to seconds: TimeInterval) {
        service.seek(to: seconds)
    }

    func togglePlayback() {
        service.togglePlayPause()
    }

    // MARK: - Backdrop audio spectrum

    /// Latest three-band spectrum snapshot for the player
    /// backdrop. Reads the lock-free shared spectrum directly;
    /// publishing happens on the audio thread only while a
    /// backdrop observation is active.
    var currentAudioSpectrum: PlaybackAudioSpectrumSnapshot {
        AudioSpectrum.shared.backdropSpectrum.snapshot()
    }

    func beginAudioSpectrumObservation() {
        AudioSpectrum.shared.beginBackdropObservation()
    }

    func endAudioSpectrumObservation() {
        AudioSpectrum.shared.endBackdropObservation()
    }

    // MARK: - Beat analysis

    /// Analyzes the current song's beats for the flowing light
    /// backdrop. Generation-guarded like MeloX's
    /// `analyzeCurrentSongBeats`: a track change or a clear
    /// bumps the generation and any in-flight result for the old
    /// song is discarded. No track or no resolved source URL
    /// leaves the timeline nil, silently.
    func analyzeCurrentSongBeats() async {
        #if os(iOS)
        // The vignette is a foreground visual: never start (or
        // keep running) a whole-track decode + CoreML pass in
        // the background. The view task re-triggers analysis
        // on return to the foreground.
        // `.inactive` (Control Center, incoming call banner)
        // still counts as foreground: starting there is
        // harmless and avoids a skipped analysis that the
        // return to `.active` would not re-trigger.
        guard UIApplication.shared.applicationState != .background else {
            EnergyDiagnostics.shared.noteBeatAnalysisSkipped()
            return
        }
        registerBeatBackgroundCancellation()
        #endif
        guard let song = currentSong,
              !song.isPodcastProgram,
              let songKey = service.currentTrack?.playbackKey,
              let sourceURL = service.currentAudioSourceURL else {
            currentBeatTimeline = nil
            return
        }
        if currentBeatTimeline != nil,
           analyzedBeatSongKey == songKey {
            return
        }
        guard !isAnalyzingBeats else { return }

        let analysisDuration = max(
            duration,
            TimeInterval(song.durationMS) / 1_000
        )
        // Duration not known yet: analyzing now would decode
        // a truncated, zero-padded segment and cache it as
        // this song's beats. Return without marking the song
        // analyzed so a later call (once the duration lands)
        // retries for real.
        guard analysisDuration > 0 else { return }

        beatAnalysisGeneration += 1
        let generation = beatAnalysisGeneration
        isAnalyzingBeats = true
        defer {
            if generation == beatAnalysisGeneration {
                isAnalyzingBeats = false
            }
        }

        do {
            EnergyDiagnostics.shared.noteBeatAnalysisStarted()
            // Prefer an already-cached file as the decode source:
            // analyzing a streamed track must not download it a
            // second time when the music cache holds it.
            #if os(iOS)
            let analysisURL = await MusicCacheManager.shared
                .anyCachedFileURL(playbackKey: songKey) ?? sourceURL
            #else
            let analysisURL = sourceURL
            #endif
            let task = Task {
                try await BeatAnalysisService.shared.analyze(
                    songKey: songKey,
                    sourceURL: analysisURL,
                    duration: analysisDuration
                )
            }
            beatTask = task
            let timeline: PlaybackBeatTimeline?
            do {
                timeline = try await task.value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The analyzer throws on decode failure (it
                // never returns nil): a cached file that
                // passes the size check but fails to decode
                // gets one retry against the original stream
                // URL before the vignette gives up.
                guard analysisURL != sourceURL else { throw error }
                let retryTask = Task {
                    try await BeatAnalysisService.shared.analyze(
                        songKey: songKey,
                        sourceURL: sourceURL,
                        duration: analysisDuration
                    )
                }
                beatTask = retryTask
                timeline = try await retryTask.value
            }
            try Task.checkCancellation()
            guard generation == beatAnalysisGeneration,
                  service.currentTrack?.playbackKey == songKey,
                  service.currentAudioSourceURL == sourceURL else {
                return
            }
            currentBeatTimeline = timeline
            analyzedBeatSongKey = timeline == nil ? nil : songKey
        } catch is CancellationError {
            guard generation == beatAnalysisGeneration else {
                return
            }
            return
        } catch {
            guard generation == beatAnalysisGeneration,
                  service.currentTrack?.playbackKey == songKey,
                  service.currentAudioSourceURL == sourceURL else {
                return
            }
            currentBeatTimeline = nil
            analyzedBeatSongKey = nil
        }
    }

    func clearCurrentSongBeatAnalysis() {
        resetBeatAnalysis()
    }

    private func resetBeatAnalysis() {
        beatAnalysisGeneration += 1
        beatTask?.cancel()
        beatTask = nil
        isAnalyzingBeats = false
        analyzedBeatSongKey = nil
        currentBeatTimeline = nil
    }

    #if os(iOS)
    /// Cancels an in-flight analysis the moment the app leaves
    /// the foreground; the analyzer checks cancellation between
    /// segments, so the decode/inference burst stops within
    /// one 32-second segment instead of running to completion
    /// behind the lock screen.
    private func registerBeatBackgroundCancellation() {
        guard beatBackgroundObserver == nil else { return }
        beatBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isAnalyzingBeats else { return }
                EnergyDiagnostics.shared.noteBeatAnalysisSkipped()
                self.beatAnalysisGeneration += 1
                self.beatTask?.cancel()
                self.beatTask = nil
                self.isAnalyzingBeats = false
            }
        }
    }
    #endif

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

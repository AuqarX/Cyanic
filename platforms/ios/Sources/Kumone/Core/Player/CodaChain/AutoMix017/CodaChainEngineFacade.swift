// SPDX-License-Identifier: GPL-3.0-only
// Cyanic CodaChain integration contract for the Coda 0.1.7 AutoMix port.
//
// The CodaChain engine facade has not landed yet, so this file is the
// contract it must satisfy: the exact deck surface Coda 0.1.7's
// `AutoMixDeckTransitionController` drove on `AudioPlaybackDeck`, plus
// the build-145 additions (loudness trim, master limiter, single-deck
// fallback, route rebuild). `AutoMix017Engine` implements Coda's
// `AudioPlaybackEngine` surface on top of this contract; when the real
// `CodaChainEngine` lands it conforms here and nothing above it moves.

@preconcurrency import AVFoundation
import Foundation

/// An address a deck can open, as AutoMix hands it around.
/// (Coda 0.1.7 `PlaybackSource`, renamed for the 017 chain.)
struct AutoMix017PlaybackSource: Equatable, Sendable {
    let url: URL
    /// File extension or container name, for the analyzer's staged copy.
    let format: String?
    var bufferDuration: TimeInterval = 8
    /// Request headers the stream needs (NetEase/QQ CDN links refuse
    /// headerless requests); empty for local files and LX links that
    /// carry their own signature.
    var headers: [String: String] = [:]
}

/// Playback state of one deck, as the engine surface exposes it.
/// (Coda 0.1.7 `AudioPlaybackState` equivalent.)
enum CodaChainDeckState: Equatable, Sendable {
    case idle
    case loading
    case ready
    case playing
    case paused
    case ended
    case failed
}

/// One playback deck behind the CodaChain engine facade.
///
/// Frame-level injection contract: `volume`, `rate` and the AutoMix EQ
/// setters are called on the transition envelope's 20 ms tick and must
/// take effect without zipper noise — the engine smooths per render
/// frame if its gain stage needs it. `volume` is a *linear gain* in
/// `0...2`, not an `AVPlayer.volume`: the loudness boost's positive
/// half (build-145 item ④) needs gain above unity, so the engine must
/// route deck gain through a node/mixer gain that can exceed 1.0 (or
/// carry the excess on an EQ makeup stage) rather than clamping at
/// the player's volume ceiling.
@MainActor
protocol CodaChainDeck: AnyObject {
    // Callbacks. The active deck's go to the player; the standby
    // deck's are observed by the transition controller only.
    var onStateChanged: (() -> Void)? { get set }
    var onSeekCompleted: (() -> Void)? { get set }
    var onEnded: (() -> Void)? { get set }
    var onFailure: ((Error) -> Void)? { get set }

    /// Streaming-cache mirror sink: receives every HTTP byte chunk
    /// the deck fetches, at its original offset. Read at `load`
    /// time by the player, so install before loading.
    var httpDataSink: ((CodaChainHTTPAudioDataChunk) -> Void)? { get set }
    /// Spectrum/metering sink: receives decoded output buffers.
    /// Setting it applies to the live player too, so the feed can
    /// move between decks at a hand-over without reloading.
    var sampleSink: ((AVAudioPCMBuffer) -> Void)? { get set }

    var state: CodaChainDeckState { get }
    /// Identity of the loaded item; changes on every `load`.
    var itemID: UUID? { get }
    /// The `identifier` handed to `load` (a Cyanic `playbackKey`).
    var identifier: String? { get }
    var error: Error? { get }
    var hasCurrentItem: Bool { get }
    var isReady: Bool { get }
    var sourceURL: URL? { get }
    var channelCount: AVAudioChannelCount { get }
    var currentPlaybackTime: TimeInterval? { get }

    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval?

    /// Linear deck gain, `0...2` (see the frame-level contract above).
    var volume: Float { get set }
    /// Playback rate; 0 pauses, values in `0.5...2` are used.
    var rate: Float { get set }

    /// Loads `source`, seeking to `startAt` before reporting ready.
    /// Returns false (with `error` set) when the item cannot start;
    /// a decoder-class failure must surface as an error the caller
    /// can classify (see `AutoMix017Failure.isDecoderFailure`).
    func load(_ source: URL, identifier: String?, headers: [String: String],
              startAt: TimeInterval,
              autoplay: Bool, bufferDuration: TimeInterval,
              startTimeout: TimeInterval?) async -> Bool

    func play()
    func play(atRate rate: Float)
    func pause()
    func seek(to seconds: TimeInterval)
    /// Drops the item; the deck returns to idle at gain 0.
    func clear()

    /// Transition EQ (bass swap / exit / entry), gains in dB.
    func setAutoMixEqualizer(lowGain: Float, midGain: Float, highGain: Float)
    func resetAutoMixEqualizer()
}

/// Master-bus limiter parameters (build-145 item ⑩): ceiling
/// −1 dBFS with +3 dB makeup, Coda's shipped values. The limiter
/// itself is engine DSP; AutoMix017 owns the numbers and the
/// headroom accounting that keeps deck gains honest under it.
struct AutoMix017LimiterSettings: Equatable, Sendable {
    var enabled = true
    var ceilingDBFS = -1.0
    var makeupDB = 3.0
    static let shipped = AutoMix017LimiterSettings()
}

/// The CodaChain engine facade AutoMix017 drives. The real
/// `CodaChainEngine` conforms to this when it lands; until then the
/// integration stage supplies an adapter over the current engine.
@MainActor
protocol CodaChainEngineFacade: AnyObject {
    /// Vends a fresh deck. Called exactly twice per engine.
    func makeDeck() -> CodaChainDeck

    /// Applies master limiter settings (item ⑩). Called on engine
    /// start and whenever the settings change.
    func setMasterLimiter(_ settings: AutoMix017LimiterSettings)

    /// Rebuilds the output graph after an audio-route change
    /// (item ⑪). Must be single-flight: overlapping calls coalesce,
    /// and the rebuild must not double-start audio or leave the
    /// active deck silent. The active deck keeps its position.
    func rebuildForRouteChange() async

    /// Single-deck fallback fade (item ⑤): ramps the *active*
    /// deck's gain to zero over `duration` following `curve`, then
    /// calls `completion` on the main actor. The player then
    /// advances with the plan's `incomingStartTime` as the start
    /// offset, so the incoming song still enters on its phrase
    /// point instead of 0 s.
    func fadeOutActiveDeck(duration: TimeInterval, curve: AutoMixFadeCurve,
                           completion: @escaping @MainActor () -> Void)
}

/// Per-transition gain staging computed by the coordinator from the
/// pair analysis (build-145 items ①④⑩). Trims are whole-song
/// constants toward the −11 LUFS house level; the ride is the seam
/// level correction, capped +1/−2 dB and bounded by the incoming
/// track's remaining boost headroom.
struct AutoMix017GainStaging: Equatable, Sendable {
    var outgoingTrimDB = 0.0
    var incomingTrimDB = 0.0
    var rideDB = 0.0
    var limiter = AutoMix017LimiterSettings.shipped

    static let unity = AutoMix017GainStaging()
}

/// Coda's stream start timeout (`StreamAttempts.noDataTimeout`).
enum AutoMix017StreamTimeout {
    static let noData: TimeInterval = 12
}

/// Failure description/classification (Coda `PlaybackFailure`).
enum AutoMix017Failure {
    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code): \(nsError.localizedDescription)"
    }

    /// Whether the failure is a decoder-class failure — the kind
    /// build-145 retries once with a fresh URL before giving up
    /// (the FLAC decoder-creation failure that cancelled the
    /// build-144 transition). Network/HTTP failures are not
    /// decoder-class: a fresh URL from the same resolver would
    /// fail the same way, so they go straight to fallback.
    static func isDecoderFailure(_ error: Error) -> Bool {
        // The CodaChain streaming player's own failure classes:
        // parser/codec failures are decoder-class (a fresh URL or
        // a whole-file open can succeed where the stream parse
        // failed); network and engine failures are not.
        if let playerError = error as? CodaChainAudioPlayerError {
            switch playerError {
            case .streamParseBytesFailure(_), .codecError:
                return true
            case .audioSystemError(.fileStreamError(_)),
                 .audioSystemError(.converterError(_)):
                return true
            case .audioSystemError(_), .dataNotFound, .networkError(_), .other:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == AVFoundationErrorDomain {
            switch nsError.code {
            case AVError.Code.decodeFailed.rawValue,
                 AVError.Code.fileFormatNotRecognized.rawValue,
                 AVError.Code.mediaDiscontinuity.rawValue,
                 AVError.Code.noLongerPlayable.rawValue:
                return true
            default:
                return false
            }
        }
        // CoreMedia / OSStatus decoder failures surface with these
        // domains on the engine chain.
        if nsError.domain == "NSOSStatusErrorDomain" {
            return [-11828, -11829, -12783, -12784].contains(nsError.code)
        }
        if let preparation = error as? AutoMixPreparationError,
           case .itemFailed(let underlying) = preparation,
           let underlying {
            return isDecoderFailure(underlying)
        }
        return false
    }
}

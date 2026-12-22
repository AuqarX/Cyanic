// CodaChain engine settings adapter for Cyanic.
//
// The Coda chain reads a handful of user settings (audio cache on/off
// and cap, stream timeouts, log verbosity). Cyanic's `SettingsManager`
// is not modified by this port; instead the engine takes this value
// snapshot, and the integration stage fills it from `SettingsManager`
// and `MusicCacheManager` when it wires `CodaChainEngine` into
// `PlayerService`. Defaults below reproduce Coda 0.1.7's shipped
// behavior, so the engine is fully functional before that wiring
// (one user-approved exception: the 96 kHz output-rate cap,
// fix241 — see `maximumOutputSampleRate`).
//
// Integration wiring checklist (values to fill from Cyanic settings):
// - `enableAudioCache` / `maximumCacheFileBytes`: from
//   `MusicCacheManager.effectiveLimitBytes()` (> 0 means caching on;
//   the mirror session itself re-checks the cap in `beginMirror`).
// - `userAgent`: leave as the LX agent for LX-resolved streams;
//   official NetEase/QQ streams carry their own headers from the
//   resolver and override it per request.
// - `decryptorProvider`: installed by default
//   (`CodaChainContentDecryptorProvider`), as Coda decrypts
//   encrypted streams inline; plain streams need none.

import Foundation

/// Settings snapshot consumed by `CodaChainEngine` and its decks.
/// Held on the main actor by the engine; decks read it at load time.
struct CodaChainEngineSettings {
    /// Whether streamed bytes may be mirrored into the music cache.
    var enableAudioCache: Bool = true
    /// Largest single file the cache mirror accepts, in bytes.
    /// Matches Coda's per-file guard (`StreamingAudioCacheFile`
    /// rejects a stream whose total length exceeds this).
    var maximumCacheFileBytes: Int64 = 512_000_000
    /// Seconds of decoded audio a deck buffers before it may start.
    var bufferDuration: TimeInterval = 8
    /// Buffer target for `load(..., extendedBuffer: true)` — the
    /// long-form / weak-network path keeps more audio decoded ahead.
    var extendedBufferDuration: TimeInterval = 30
    /// Effective extended-buffer target after the low-memory
    /// device cap (内存优化 B 组): low-tier devices fall
    /// back to the 8 s default tier so two decks stay near
    /// 6 MB instead of ~23 MB. The stored setting above is
    /// untouched — only the value handed to a deck is capped,
    /// and the deck re-applies the same cap as the final
    /// build point for direct callers.
    var effectiveExtendedBufferDuration: TimeInterval {
        DeviceMemoryTier.current.cappedBufferDuration(extendedBufferDuration)
    }
    /// Fails a load when no audio has started this long after loading
    /// began (Coda `StreamAttempts.noDataTimeout`, 12 s).
    var startTimeout: TimeInterval? = StreamAttempts.noDataTimeout
    /// Whole-file fallback download: a server silent this long will
    /// not send the file (the same no-data budget, one source).
    var noDataTimeout: TimeInterval = StreamAttempts.noDataTimeout
    /// User-Agent sent on stream and whole-file requests unless the
    /// caller supplies its own. Coda's LX agent string, verbatim.
    var userAgent: String = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36"
    /// Cap on the deck output sample rate; 0 keeps the source rate
    /// (Coda behavior: a 192 kHz FLAC decodes and converts at
    /// 192 kHz, the engine resamples at the output).
    ///
    /// fix241 (heat, user-approved deviation from Coda
    /// 0.1.7): the default caps the graph at 96 kHz.
    /// Sources at or below 96 kHz are untouched; a
    /// 192 kHz Hi-Res source decodes and runs the
    /// rate/EQ/limiter chain at 96 kHz instead of
    /// 192 kHz, roughly halving that leg's CPU. The
    /// served tier itself is unchanged — resolution
    /// still picks the highest playable quality, only
    /// the in-graph processing rate is capped. No
    /// assignment point overrides this default today
    /// (`PlayerService.refreshChainSettings` folds
    /// only the cache limit into the snapshot), and
    /// the battery report's 采样率封顶 row reads this
    /// same default so the cap stays visible.
    var maximumOutputSampleRate: Double = 96_000
    /// Enables the chain's OSLog debug lines. Error lines always
    /// reach `DiagnosticLogStore` through `CodaChainLog`.
    var enableStreamingLogs: Bool = false
    /// Encrypted-stream support (QMC / Qishui), Coda's
    /// `ContentDecryption` behind the injection pair in
    /// `CodaChainStreamDecryptor.swift`: installed by default,
    /// as Coda decrypts encrypted streams inline; nil would
    /// play only plain streams.
    var decryptorProvider: (any CodaChainDecryptorProviding)? =
        CodaChainContentDecryptorProvider()

    static let `default` = CodaChainEngineSettings()
}

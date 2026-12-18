// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/PlaybackDiagnostics.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
import Foundation

/// How each song found its stream: every source's answer, each load, timeout,
/// retry and skip. Written into Cyanic's diagnostic journal
/// (`DiagnosticLogStore`, category 播放引擎) through `CodaChainLog`, so a
/// failure on a device can be read back afterwards from Settings › 诊断日志.
/// Titles are kept short; no account data is written.
enum CodaChainPlaybackDiagnostics {
    static func note(_ message: String) {
        // Source answers and retries are indented under their song; failures stand out.
        let lowered = message.lowercased()
        let failed = lowered.contains("failed") || lowered.hasPrefix("unplayable") || lowered.hasPrefix("stall")
        if failed {
            CodaChainLog.warning(category: CodaChainLog.engineCategory, message: message,
                                 runCategory: .source)
        } else {
            CodaChainLog.info(category: CodaChainLog.engineCategory, message: message,
                              runCategory: .source)
        }
    }

    /// The song, as the journal names it. Cyanic's `Track.id` alone
    /// collides across platforms, so the journal keys on
    /// `playbackKey` (source + provider ID + title + artists).
    static func name(_ track: Track) -> String {
        "\(track.playbackKey) 《\(track.name.prefix(24))》"
    }
}

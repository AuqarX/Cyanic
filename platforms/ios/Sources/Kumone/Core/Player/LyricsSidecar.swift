// SPDX-License-Identifier: AGPL-3.0-or-later
// Ported from Coda (https://github.com/GJY1026/Coda, HEAD 6bcc56c)
// AutoMix implementation, adapted for Cyanic's iOS playback pipeline.
// Original file: Sources/Coda/Core/Player/LyricsSidecar.swift

import Foundation

/// Persists timed lyrics as a plain `.lrc` next to the
/// cached audio (Coda's `LyricsSidecar`, iOS form).
///
/// The score compiler's echo throw and the vocal-exchange
/// compile decide where the vocal changes hands by asking
/// `Audition.Lyrics.load(for:)` where the outgoing line
/// ends — and that reads a `.lrc` sidecar off disk.
/// Cyanic's main planner path feeds lyric timing from
/// memory, but the offline compile paths only see the
/// file; without a writer they always degrade for want
/// of words. The lyrics are already fetched for the
/// lyrics panel and the planner; they just stayed in
/// memory.
///
/// Cyanic has no single "raw LRC body" (its lines arrive
/// parsed from several sources), so the writer
/// serialises the parsed lines back to LRC. The round
/// trip through `Audition.Lyrics.parse` is lossless for
/// what the compiler reads: line starts and text.
enum LyricsSidecar {

    /// The stand-in body for a track with no words at all.
    private static let instrumentalMarker = "纯音乐，请欣赏"

    /// Serialises parsed lines to LRC text. Lines with
    /// no text are skipped; timestamps are written at
    /// centisecond precision, the format's own grain.
    static func lrcText(from lines: [LyricLine]) -> String {
        var out = ""
        for line in lines where !line.text.isEmpty {
            let total = max(line.time, 0)
            let minutes = Int(total) / 60
            let seconds = total - Double(minutes * 60)
            out += String(format: "[%02d:%05.2f]%@\n", minutes, seconds, line.text)
        }
        return out
    }

    /// Write `lines` as `<audio>.lrc`, unless there is
    /// nothing worth writing. Returns whether the
    /// sidecar is on disk afterwards; callers treat a
    /// failure as "no lyrics", the pre-existing
    /// behaviour.
    @discardableResult
    static func write(lines: [LyricLine], for audio: URL) -> Bool {
        write(lrcText(from: lines), for: audio)
    }

    /// Write raw LRC text as `<audio>.lrc`, validated
    /// through the same parser the hand-over will use:
    /// an untimed body, or one that survives only as
    /// credits, is worth no file.
    @discardableResult
    static func write(_ lrc: String?, for audio: URL) -> Bool {
        guard let lrc, !lrc.isEmpty,
              FileManager.default.fileExists(atPath: audio.path) else { return false }
        let lines = Self.timedLineTexts(in: lrc)
        guard !lines.isEmpty else { return false }
        // Instrumental: a marker line (plus at most a
        // couple of credits) is all that comes back.
        guard !(lines.count <= 10 && lines.contains { $0.contains(instrumentalMarker) })
        else { return false }

        let url = Self.sidecarURL(for: audio)
        guard let data = lrc.data(using: .utf8) else { return false }
        // The same track comes round again every session;
        // re-writing identical bytes only churns mtimes.
        if let existing = try? Data(contentsOf: url), existing == data { return true }

        // Temp file + rename: a reader of a half-written
        // `.lrc` would parse a truncated last line as
        // gospel.
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).lrc")
        do {
            try data.write(to: temporary)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: temporary, to: url)
            return true
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
    }

    /// Whether a sidecar already sits next to `audio`
    /// (the prefetch path skips its lyric fetch then —
    /// a published track's words are as good as
    /// immutable, and an upstream edit is picked up
    /// whenever the audio is re-cached).
    static func exists(for audio: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: Self.sidecarURL(for: audio).path)
    }

    /// `<audio>.lrc` beside the cached file.
    static func sidecarURL(for audio: URL) -> URL {
        audio.deletingPathExtension().appendingPathExtension("lrc")
    }

    /// Texts of the timed lines in an LRC body (one entry
    /// per `[mm:ss.xx]` tag; untimed lines and metadata
    /// tags are dropped). Validation only — the panel's
    /// own parser stays authoritative for display.
    static func timedLineTexts(in lrc: String) -> [String] {
        var texts: [String] = []
        for rawLine in lrc.split(separator: "\n", omittingEmptySubsequences: false) {
            var rest = rawLine[...]
            var timed = false
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if tag.contains(":"), tag.first?.isNumber == true { timed = true }
                rest = rest[rest.index(after: close)...]
            }
            if timed { texts.append(String(rest)) }
        }
        return texts
    }
}

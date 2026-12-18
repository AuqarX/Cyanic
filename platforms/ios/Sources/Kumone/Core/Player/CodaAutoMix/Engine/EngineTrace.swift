// SPDX-License-Identifier: AGPL-3.0-or-later
// Ported from Coda (https://github.com/GJY1026/Coda, HEAD 6bcc56c)
// AutoMix implementation, adapted for Cyanic's iOS playback pipeline.
// Original file: Sources/Coda/Core/Player/Engine/EngineTrace.swift

import Foundation

// The knob-level flight recorder for the playback engine
// (Coda's EngineTrace, iOS form).
//
// `DiagnosticLogStore` records *intent*: a plan was made, an
// overlap began, a deck was reset. That is the right altitude
// for "how did this seam get here" and useless for the bugs
// the field keeps hitting — an outgoing deck that fades out
// and comes back, a deck that stutters as if something
// re-scheduled it, a seam that never audibly happened. All
// three are stories about *writes*: which knob, in which
// order, from which call site. So the writes go into a fixed
// ring in memory and are only spelled out as text when a
// seam finishes or a watchdog trips.
//
// Threading: the ring is confined to the main actor (every
// knob write in `EngineAudioPlayer` already hops there), so
// `record` is a struct assignment and two integer ops — no
// allocation, no string building. Only `dump` formats
// anything, a handful of times a song.
//
// Default off, as in Coda's shipped Release
// (`verboseEngineTrace` is a DEBUG-first-run default there):
// the capability is in the build, the cost is one branch.

/// Which chain a trace line is about: the two deck roles
/// (roles flip at adoption; the line records the role the
/// deck held when written), the segment player, or the
/// output itself for the underrun sentinel.
enum TraceDeck: UInt8, Sendable {
    case primary, secondary, segment, output

    var name: String {
        switch self {
        case .primary: return "pri"
        case .secondary: return "sec"
        case .segment: return "seg"
        case .output: return "out"
        }
    }
}

/// What kind of write this was. The event decides how
/// `dump` names the three numbers a line carries.
enum TraceEvent: UInt8, Sendable {
    /// v0 = requested deck gain, v1 = mixer level written,
    /// v2 = EQ excess dB the overflow became.
    case fader
    /// v0 = old tempo factor, v1 = new tempo factor.
    case rate
    /// v0 = media position, v1 = generation.
    case play
    case stop
    /// v0 = splice start (outgoing media time).
    case scheduleSegment
    /// A sentinel fired. v0/v1 carry what it measured.
    case alarm
    /// Seam capture levels: v0 = RMS, v1 = peak.
    case level

    var name: String {
        switch self {
        case .fader: return "fader"
        case .rate: return "rate"
        case .play: return "play"
        case .stop: return "stop"
        case .scheduleSegment: return "schedSeg"
        case .alarm: return "ALARM"
        case .level: return "level"
        }
    }
}

/// The call site, named. Every knob write passes one of
/// these so a dump can say *who* wrote.
enum TraceReason: String, Sendable {
    case homeGain
    case overlapAutomation
    case spliceHead
    case spliceTail
    case deckReset
    case graphRebuild
    case seamLevels
    /// The automation driver missed its 5 ms cadence by a
    /// wide margin, or the engine was found stopped while
    /// playing — the iOS stand-in for macOS's
    /// `kAudioDeviceProcessorOverload` sentinel.
    case renderUnderrun
    case stallWatchdog
}

/// Which repeated writes are worth a slot: a write whose
/// value is where the last one left it is not recorded,
/// except the first write after a reason change (a knob
/// arriving at the same value from a different call site
/// is a real event — it is how a hand-over between call
/// sites shows up). Quantised to `epsilon` because these
/// are floats that have been through a dB conversion.
enum EngineTraceCoalesce {
    static let epsilon = 1e-4

    static func quantised(_ value: Double) -> Int64 {
        Int64((value / epsilon).rounded())
    }

    static func shouldRecord(value: Double, reason: TraceReason,
                             lastValue: Double?, lastReason: TraceReason?) -> Bool {
        guard let lastValue, let lastReason else { return true }
        if reason != lastReason { return true }
        return quantised(value) != quantised(lastValue)
    }
}

/// One recorded write. A POD of fixed size: recording is a
/// single struct assignment into a pre-allocated slot.
struct EngineTraceEntry: Sendable {
    var at: Double = 0
    var deck: TraceDeck = .primary
    var event: TraceEvent = .fader
    var reason: TraceReason = .homeGain
    var v0: Double = 0
    var v1: Double = 0
    var v2: Double = 0
}

/// A fixed-size ring of the engine's knob writes, plus
/// the dump. Main-actor confined by construction (the
/// engine's writes are); the coalescing state lives here
/// so call sites stay one-liners.
@MainActor
final class EngineTraceRing {

    /// Sized to hold a whole seam and its run-up: with
    /// no-op automation writes coalesced away that is
    /// most of a minute of hand-over, and many minutes of
    /// ordinary playback.
    static let capacity = 2048

    /// The whole instrument's off switch. False is the
    /// shipping default and makes `record` one branch.
    var isEnabled = false

    private var entries = [EngineTraceEntry](repeating: EngineTraceEntry(),
                                             count: EngineTraceRing.capacity)
    private var next = 0
    private var wrapped = false
    /// Everything ever recorded, including what rolled
    /// over — so a dump can say how much it is *not*
    /// showing.
    private(set) var total = 0
    /// Render-underrun sentinel count (iOS equivalent of
    /// Coda's macOS overload sentinel).
    private(set) var underrunCount = 0

    private var lastFader: [TraceDeck: (value: Double, reason: TraceReason)] = [:]
    private var lastRate: [TraceDeck: (value: Double, reason: TraceReason)] = [:]

    /// Monotonic seconds since boot, the clock host time
    /// is derived from.
    static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    func record(_ event: TraceEvent, _ deck: TraceDeck, _ reason: TraceReason,
                _ v0: Double = 0, _ v1: Double = 0, _ v2: Double = 0) {
        guard isEnabled else { return }
        // Coalesce the two high-rate knob streams; every
        // other event is rare enough to keep whole.
        switch event {
        case .fader:
            let last = lastFader[deck]
            guard EngineTraceCoalesce.shouldRecord(
                value: v0, reason: reason,
                lastValue: last?.value, lastReason: last?.reason) else { return }
            lastFader[deck] = (v0, reason)
        case .rate:
            let last = lastRate[deck]
            guard EngineTraceCoalesce.shouldRecord(
                value: v1, reason: reason,
                lastValue: last?.value, lastReason: last?.reason) else { return }
            lastRate[deck] = (v1, reason)
        default:
            break
        }
        entries[next] = EngineTraceEntry(at: Self.now(), deck: deck, event: event,
                                         reason: reason, v0: v0, v1: v1, v2: v2)
        next += 1
        if next == Self.capacity {
            next = 0
            wrapped = true
        }
        total += 1
    }

    /// The iOS overload sentinel: the automation driver
    /// (or the engine itself) missed its render cadence.
    /// Counted even when the ring is off — the count is
    /// one integer and the seam log reads it either way.
    func noteRenderUnderrun(lateMilliseconds: Double) {
        underrunCount += 1
        record(.alarm, .output, .renderUnderrun,
               lateMilliseconds, Double(underrunCount), 0)
    }

    /// Oldest first. Allocates, so only ever called from
    /// a dump.
    func snapshot() -> [EngineTraceEntry] {
        guard wrapped else { return Array(entries[0..<next]) }
        return Array(entries[next...]) + Array(entries[0..<next])
    }

    func clear() {
        next = 0
        wrapped = false
        total = 0
        lastFader = [:]
        lastRate = [:]
    }

    /// Renders and writes the ring, returning the file
    /// name for the journal line (nil when off or the
    /// write failed — a full disk must not take playback
    /// down with it).
    func dump(reason: String) -> String? {
        guard isEnabled else { return nil }
        return EngineTrace.write(snapshot(), reason: reason, total: total)
    }
}

/// Formatting and file handling for a ring dump.
/// Separate from the ring so the text side can be
/// exercised without an engine.
enum EngineTrace {

    /// Keep the newest this many dumps; a field session
    /// wants recent specimens, not an archive.
    static let keepFiles = 40

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("seamtraces", isDirectory: true)
    }

    /// `+12.3456 pri fader overlapAutomation req=0.7500 level=0.6120 excess=+0.00dB`
    /// Times are relative to the first entry in the dump.
    static func line(_ e: EngineTraceEntry, origin: Double) -> String {
        let values: String
        switch e.event {
        case .fader:
            values = String(format: "req=%.4f level=%.4f excess=%+.2fdB", e.v0, e.v1, e.v2)
        case .rate:
            values = String(format: "×%.4f → ×%.4f", e.v0, e.v1)
        case .play:
            values = String(format: "at=%.3f gen=%.0f", e.v0, e.v1)
        case .stop:
            values = String(format: "at=%.3f gen=%.0f", e.v0, e.v1)
        case .scheduleSegment:
            values = String(format: "splice=%.3f", e.v0)
        case .alarm:
            values = String(format: "late=%.1fms count=%.0f", e.v0, e.v1)
        case .level:
            values = String(format: "rms=%.4f peak=%.4f", e.v0, e.v1)
        }
        return String(format: "%+10.4f ", e.at - origin)
            + pad(e.deck.name, 4) + pad(e.event.name, 10)
            + pad(e.reason.rawValue, 19) + values
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }

    /// The whole dump as text, header included. Pure, so
    /// the self-check can read it.
    static func render(_ entries: [EngineTraceEntry], reason: String, total: Int) -> String {
        let origin = entries.first?.at ?? 0
        var out = "# cyanic engine trace — reason=\(reason)\n"
        out += "# written \(ISO8601DateFormatter().string(from: Date()))\n"
        out += "# \(entries.count) entries shown of \(total) recorded"
        out += total > entries.count ? " (\(total - entries.count) rolled over)\n" : "\n"
        out += "#     t(s)   deck event     by                 values\n"
        for entry in entries {
            out += line(entry, origin: origin) + "\n"
        }
        return out
    }

    /// Write a dump and prune the directory.
    static func write(_ entries: [EngineTraceEntry], reason: String, total: Int) -> String? {
        let dir = directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "")
        let safeReason = reason.replacingOccurrences(of: "/", with: "-")
        let url = dir.appendingPathComponent("\(stamp)-\(safeReason).log")
        let text = render(entries, reason: reason, total: total)
        guard (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil else {
            return nil
        }
        prune(dir)
        return url.lastPathComponent
    }

    /// Keep the newest `keeping` files in `dir` by
    /// modification date and drop the rest.
    static func prune(_ dir: URL, keeping: Int = keepFiles) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            return a > b
        }
        for stale in sorted.dropFirst(keeping) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    /// RMS and peak of a mono capture lane, for the seam
    /// level line. Pure; empty input reads as silence.
    static func levels(of samples: [Float]) -> (rms: Double, peak: Double) {
        guard !samples.isEmpty else { return (0, 0) }
        var sumSquares = 0.0
        var peak = 0.0
        for sample in samples {
            let value = Double(sample)
            sumSquares += value * value
            peak = max(peak, abs(value))
        }
        return ((sumSquares / Double(samples.count)).squareRoot(), peak)
    }
}

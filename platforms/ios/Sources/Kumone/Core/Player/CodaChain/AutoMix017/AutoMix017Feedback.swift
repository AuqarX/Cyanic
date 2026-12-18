// SPDX-License-Identifier: GPL-3.0-only
// Build-145 parity addition for the Coda 0.1.7 AutoMix port:
// seam audition + listening feedback learning (item ⑫).
//
// Coda 0.1.7 has no audition or feedback surface. The build-145
// chain journalled every marked seam (`AutoMixFeedbackLog`) and
// could jump the outgoing deck to just before the seam to hear it
// (`auditionNextSeam`). This file carries the corpus and the
// learning half: marks are appended as JSON lines keyed by
// playbackKey, and the corpus feeds a bounded confidence-threshold
// bias — a run of "bad" marks on smart seams raises the bar for
// offering one, a run of "good" marks lowers it back. The bias is
// deliberately small (±0.10) and slow: feedback tunes the gate,
// it does not become the gate.

import Foundation

enum AutoMix017Feedback {

    enum Verdict: String, Codable, Sendable {
        case good, bad
    }

    /// One corpus line. Schema-stable: fields are only added,
    /// meaning changes bump `v`.
    struct Entry: Codable, Sendable {
        static let currentVersion = 1

        var v = Entry.currentVersion
        var at: Date
        var verdict: Verdict
        var outgoingKey: String
        var incomingKey: String
        /// Plan kind raw value (`smart` / `fixed` / `fallback`).
        var planKind: String
        var outgoingStartTime: TimeInterval
        var incomingStartTime: TimeInterval
        var duration: TimeInterval
        var confidence: Double?
        /// Path that actually ran: dualDeck / singleDeckFade.
        var path: String
        /// Seam calibration in force, ms (route bucket value).
        var seamHeadMilliseconds: Double?
    }

    /// The last executed (or armed) seam, kept so a mark placed
    /// after the fact still names the seam it judges.
    struct SeamRecord: Sendable {
        var outgoingKey: String
        var incomingKey: String
        var plan: AutoMixTransitionPlan
        var path: String
        var seamHeadMilliseconds: Double?
    }

    // MARK: - Corpus

    private static var corpusURL: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("automix017-feedback.jsonl")
    }

    /// Appends one mark to the corpus. Fire-and-forget on a
    /// background queue; a failed write loses the mark, never the
    /// playback.
    static func append(_ entry: Entry) {
        let url = corpusURL
        DispatchQueue.global(qos: .utility).async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard var data = try? encoder.encode(entry) else { return }
            data.append(0x0A)
            let directory = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: [.atomic])
            }
        }
    }

    /// Reads the corpus back (newest last). Used by the bias
    /// computation and diagnostics; unreadable lines are skipped.
    static func loadEntries() -> [Entry] {
        guard let data = try? Data(contentsOf: corpusURL),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap {
            try? decoder.decode(Entry.self, from: Data($0.utf8))
        }
    }

    // MARK: - Learning: confidence-threshold bias

    /// Bounded bias on `minimumAnalysisConfidence` from recent
    /// smart-seam marks: each net "bad" over the last 20 smart
    /// marks raises the threshold by 0.01, each net "good" lowers
    /// it, clamped to ±0.10. Fallback/fixed marks do not count —
    /// they judge the fallback, not the smart gate.
    static func confidenceBias(entries: [Entry]) -> Double {
        let smart = entries.filter { $0.planKind == AutoMixTransitionKind.smart.rawValue }
        let recent = smart.suffix(20)
        guard recent.count >= 3 else { return 0 }
        let bad = recent.filter { $0.verdict == .bad }.count
        let good = recent.count - bad
        let bias = Double(bad - good) * 0.01
        return min(max(bias, -0.10), 0.10)
    }

    /// Applies the bias to a base threshold, clamped to the
    /// settings range.
    static func effectiveMinimumConfidence(base: Double, bias: Double) -> Double {
        min(max(base + bias, 0.2), 0.8)
    }
}

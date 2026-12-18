#if os(iOS)
import Foundation

/// Handoff lead-time budgeting for the AutoMix incoming resolve
/// (build-145 item ⑧): the resolve budget is the P95 of recent
/// measured pre-resolve durations (seeded at the foreground
/// resolve budget plus headroom, clamped), the analysis budget
/// covers staging + computing on a slow link, and the deck-B
/// allowance is the measured preparation cost. The lead is the
/// wider of the user's prepare window and the summed budget, so
/// the incoming direct link is in hand before the arm point —
/// the transition window itself never waits on a resolve.
///
/// Moved here from the retired `AutoMixSettings.swift` during the
/// Coda 0.1.7 chain swap; `LXHostCoordinator` is the consumer.
enum AutoMixHandoffBudget {
    /// Staging a streamed FLAC plus the analysis pass.
    static let analysisBudget: TimeInterval = 45
    /// Before any sample exists: foreground budget (12 s)
    /// plus headroom for one slow slot retry.
    static let resolveSeed: TimeInterval = 15
    static let resolveFloor: TimeInterval = 8
    static let resolveCeiling: TimeInterval = 30

    static func p95(_ samples: [TimeInterval]) -> TimeInterval {
        guard !samples.isEmpty else { return resolveSeed }
        let sorted = samples.sorted()
        let rank = Int((0.95 * Double(sorted.count)).rounded(.up))
        let index = min(max(rank - 1, 0), sorted.count - 1)
        return sorted[index]
    }

    static func resolveBudget(samples: [TimeInterval]) -> TimeInterval {
        min(max(p95(samples), resolveFloor), resolveCeiling)
    }

    static func leadSeconds(prepareWindow: TimeInterval,
                            resolveBudget: TimeInterval,
                            analysisBudget: TimeInterval,
                            deckBAllowance: TimeInterval,
                            tailAllowance: TimeInterval) -> TimeInterval {
        max(prepareWindow,
            resolveBudget + analysisBudget + deckBAllowance + tailAllowance)
    }

    /// The last remaining-time at which an unresolved
    /// incoming track still gets to wait: past it the
    /// plan locks its fallback fade instead of hoping
    /// the stream lands inside the transition window.
    static func readinessDeadline(deckBAllowance: TimeInterval) -> TimeInterval {
        max(20, deckBAllowance + 15)
    }
}
#endif

// SPDX-License-Identifier: GPL-3.0-only
// Build-145 parity addition for the Coda 0.1.7 AutoMix port:
// seam latency learning (item ③).
//
// Coda 0.1.7 starts the incoming deck when the outgoing position
// crosses the plan's start time and assumes the deck is audible at
// its planned position immediately. It is not: deck start latency
// (buffer prime, time-pitch engagement, output route) shifts the
// incoming grid against the outgoing one by a device-and-route
// dependent offset. The build-145 chain learned this offset from
// its own seams (`SeamLatencyCalibration`); this is the same
// learning loop re-aimed at the live dual-deck overlap: each
// transition measures the incoming deck's position error against
// its tempo-envelope expectation and folds the implied latency
// into a per-route estimate. The compensation starts the incoming
// deck that much earlier on the next seam. A manual pin
// (`headLatencyPinMS`, item ⑬) overrides the learned value.

import Foundation

struct AutoMix017SeamCalibration: Codable, Equatable, Sendable {

    /// Field default before any measurement on this device
    /// (build-145 shipped 19 ms; same order for one output buffer
    /// plus graph latency).
    static let fieldDefaultMilliseconds = 19.0
    /// The estimate can never leave this range.
    static let bounds: ClosedRange<Double> = 0...60
    /// EMA weight per trusted measurement.
    static let smoothing = 0.3
    /// Position errors beyond this are not latency, they are a
    /// stall or a misread clock; the measurement is discarded.
    static let maxPlausibleErrorMilliseconds = 120.0

    /// Compensation the next seam will apply, in milliseconds.
    var headMilliseconds = AutoMix017SeamCalibration.fieldDefaultMilliseconds
    /// Trusted measurements folded in so far.
    var headCount = 0
    /// Tail (hand-over completion) error, observation only —
    /// journalled, never applied (build-145 kept the same rule:
    /// the tail residual is inside measurement noise).
    var tailMilliseconds = 0.0
    var tailCount = 0

    /// Folds a trusted head measurement in. The argument is the
    /// *implied latency* (applied compensation minus the observed
    /// position error), not the raw residual: feeding the residual
    /// in would drive the estimate to zero over a few seams.
    mutating func foldHead(impliedMilliseconds: Double) {
        headMilliseconds = Self.folded(headMilliseconds, impliedMilliseconds,
                                       first: headCount == 0)
        headCount += 1
    }

    mutating func foldTail(impliedMilliseconds: Double) {
        tailMilliseconds = Self.folded(tailMilliseconds, impliedMilliseconds,
                                       first: tailCount == 0, clamped: false)
        tailCount += 1
    }

    /// The first trusted measurement replaces the shipped default
    /// outright (it is a number from *this* device); later ones
    /// move the estimate by `smoothing`.
    private static func folded(_ current: Double, _ measured: Double,
                               first: Bool, clamped: Bool = true) -> Double {
        let next = first ? measured : current + smoothing * (measured - current)
        guard clamped else { return next }
        return min(max(next, bounds.lowerBound), bounds.upperBound)
    }
}

/// Per-route calibration store. The estimate is keyed by audio
/// route signature (item ⑪): switching to Bluetooth or AirPlay
/// starts from that route's own learned value (or the field
/// default) and re-converges independently, instead of dragging
/// the speaker's number across routes.
final class AutoMix017SeamCalibrationStore: @unchecked Sendable {

    static let shared = AutoMix017SeamCalibrationStore()

    private static let key = "automix017.seam.latencyByRoute"

    private let lock = NSLock()
    private var byRoute: [String: AutoMix017SeamCalibration]
    private var lastRouteSignature = "default"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let stored = try? JSONDecoder().decode(
               [String: AutoMix017SeamCalibration].self, from: data) {
            byRoute = stored
        } else {
            byRoute = [:]
        }
    }

    /// The calibration for a route signature (field default when
    /// the route has never been measured).
    func calibration(forRoute signature: String) -> AutoMix017SeamCalibration {
        lock.lock(); defer { lock.unlock() }
        return byRoute[signature] ?? AutoMix017SeamCalibration()
    }

    /// Compensation for the next seam on `signature`: the manual
    /// pin when set, otherwise the learned value. Clamped either
    /// way.
    func headCompensationSeconds(forRoute signature: String,
                                 pinMilliseconds: Double?) -> TimeInterval {
        let bounds = AutoMix017SeamCalibration.bounds
        let milliseconds = pinMilliseconds ?? calibration(forRoute: signature).headMilliseconds
        return min(max(milliseconds, bounds.lowerBound), bounds.upperBound) / 1000
    }

    /// Folds a head measurement into `signature`'s estimate and
    /// persists. Returns the calibration as it now stands, for the
    /// journal line.
    @discardableResult
    func foldHead(impliedMilliseconds: Double,
                  forRoute signature: String) -> AutoMix017SeamCalibration {
        lock.lock()
        var calibration = byRoute[signature] ?? AutoMix017SeamCalibration()
        calibration.foldHead(impliedMilliseconds: impliedMilliseconds)
        byRoute[signature] = calibration
        lastRouteSignature = signature
        let snapshot = byRoute
        lock.unlock()
        persist(snapshot)
        return calibration
    }

    @discardableResult
    func foldTail(impliedMilliseconds: Double,
                  forRoute signature: String) -> AutoMix017SeamCalibration {
        lock.lock()
        var calibration = byRoute[signature] ?? AutoMix017SeamCalibration()
        calibration.foldTail(impliedMilliseconds: impliedMilliseconds)
        byRoute[signature] = calibration
        let snapshot = byRoute
        lock.unlock()
        persist(snapshot)
        return calibration
    }

    /// Converts an observed incoming-position error into the
    /// implied latency to fold in, or nil when the observation is
    /// not trustworthy. `errorSeconds` is actual minus expected
    /// incoming content position: a deck running *ahead* of its
    /// expectation means the true latency is *smaller* than the
    /// compensation applied, hence the subtraction.
    static func impliedLatencyMilliseconds(appliedCompensationSeconds: TimeInterval,
                                           errorSeconds: TimeInterval,
                                           planConfidence: Double?) -> Double? {
        let errorMS = errorSeconds * 1000
        guard errorMS.isFinite,
              abs(errorMS) <= AutoMix017SeamCalibration.maxPlausibleErrorMilliseconds
        else { return nil }
        // Only confident smart plans measure: a fallback seam's
        // grid is arbitrary, so its "error" is about the plan, not
        // the deck. (Build-145 gated on correlation ≥ 0.9; the
        // 0.1.7 equivalent evidence is the plan's confidence.)
        guard let planConfidence, planConfidence >= 0.5 else { return nil }
        return appliedCompensationSeconds * 1000 - errorMS
    }

    private func persist(_ snapshot: [String: AutoMix017SeamCalibration]) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}

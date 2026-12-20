import CoreGraphics
import Foundation

/// Scroll geometry changes every frame. Keeping it outside Observation lets
/// motion code sample the latest positions without invalidating the entire
/// lyrics view on every scroll tick.
@MainActor
final class AppleMusicLyricsGeometryCache {
    var frames: [LyricLine.ID: CGRect] = [:]
    var layoutHeights: [LyricLine.ID: CGFloat] = [:]
    var annotationHeights: [LyricLine.ID: CGFloat] = [:]
    var interludeFrames: [LyricInterlude.ID: CGRect] = [:]
    private var frameWaiters: [LyricLine.ID: [UUID: () -> Void]] = [:]

    func notifyFrameUpdated(for id: LyricLine.ID) {
        guard let waiters = frameWaiters.removeValue(forKey: id) else {
            return
        }
        for waiter in waiters.values {
            waiter()
        }
    }

    /// One-shot resume gate for a frame waiter (fix191).
    ///
    /// The build-176 crash (main thread, ~1s after a tab
    /// switch) was a CheckedContinuation resumed twice:
    /// the waiter fired through notifyFrameUpdated /
    /// removeAll, the cache then deallocated with the tab,
    /// and the timeout task woke to find `self` nil and
    /// resumed the same continuation directly — the
    /// dictionary-removal guard never saw that path.
    /// Every resume route now goes through this gate,
    /// which resumes at most once from any thread; the
    /// mirror-image hang (onCancel finding `self` nil and
    /// never resuming) is closed by firing the gate there
    /// too.
    private final class FrameWaiterGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var fired = false

        func arm(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            if fired {
                lock.unlock()
                continuation.resume()
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func fire() {
            lock.lock()
            if fired {
                lock.unlock()
                return
            }
            fired = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    /// Suspends until the next geometry update for `id` arrives or `timeout`
    /// elapses, avoiding fixed 16ms polling stalls before cascade animations.
    func waitForFrameUpdate(
        for id: LyricLine.ID,
        timeout: Duration = .milliseconds(24)
    ) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        let gate = FrameWaiterGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // The continuation body runs synchronously on the
                // caller's executor (the main actor here) before the
                // suspension point; assumeIsolated states that fact
                // for the compiler. Waiters are removed from the
                // dictionary before being fired (notifyFrameUpdated /
                // cancelFrameWaiter); the gate additionally makes
                // every out-of-dictionary resume path (timeout
                // after dealloc, cancellation after dealloc)
                // resume at most once.
                gate.arm(continuation)
                MainActor.assumeIsolated {
                    frameWaiters[id, default: [:]][token] = {
                        gate.fire()
                    }
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: timeout)
                        if let self {
                            self.cancelFrameWaiter(
                                id: id,
                                token: token
                            )
                        } else {
                            // The cache (and its waiter table) is
                            // gone; the gate decides whether this
                            // continuation still needs its one
                            // resume.
                            gate.fire()
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if let self {
                    self.cancelFrameWaiter(id: id, token: token)
                } else {
                    gate.fire()
                }
            }
        }
    }

    func remove(_ id: LyricLine.ID) {
        frames.removeValue(forKey: id)
        layoutHeights.removeValue(forKey: id)
        annotationHeights.removeValue(forKey: id)
        notifyFrameUpdated(for: id)
    }

    func removeInterlude(_ id: LyricInterlude.ID) {
        interludeFrames.removeValue(forKey: id)
    }

    func removeAll() {
        frames.removeAll(keepingCapacity: true)
        layoutHeights.removeAll(keepingCapacity: true)
        annotationHeights.removeAll(keepingCapacity: true)
        interludeFrames.removeAll(keepingCapacity: true)
        let pending = frameWaiters
        frameWaiters.removeAll(keepingCapacity: true)
        for waiters in pending.values {
            for waiter in waiters.values {
                waiter()
            }
        }
    }

    private func cancelFrameWaiter(id: LyricLine.ID, token: UUID) {
        let waiter = frameWaiters[id]?.removeValue(forKey: token)
        if frameWaiters[id]?.isEmpty == true {
            frameWaiters.removeValue(forKey: id)
        }
        waiter?()
    }
}

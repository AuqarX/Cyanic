#if os(iOS)
import CommonCrypto
import Observation
import Combine
import Foundation
import JavaScriptCore
import Security
import UIKit

/// iOS counterpart of LX Mobile's QuickJS bridge.  The provider script stays
/// user supplied; this class only implements the LX 2.0 host protocol.
@MainActor
@Observable
final class LXUserAPIService {
    struct ResolvedURL: Sendable {
        let url: URL
        /// The tier the stream is verified to play at: the
        /// file-measured tier when the header could be read, else
        /// the source's returned label. Never a tier the file was
        /// measured below.
        let quality: String
        /// The catalogue platform that really served the file (differs from the song's own platform when a
        /// cross-platform match supplied it). nil = the song's own platform.
        var platform: String? = nil
        /// The tier label exactly as the source returned it
        /// (`type` / `quality` / `format`), kept beside the
        /// verified tier so a label the file contradicted stays
        /// visible in the log instead of being silently replaced.
        var providerLabel: String? = nil
        /// Canonical tier measured from the audio file header
        /// during resolution; nil when the header could not be
        /// read (the label then stands, unverified).
        var measuredQuality: String? = nil
        /// True when this answer came from the resolve cache
        /// (the URL was resolved earlier and is still inside its
        /// TTL) instead of a fresh source request.
        var fromCache: Bool = false
        /// True when a background pre-resolve produced this URL
        /// before playback asked for it.
        var fromPreResolve: Bool = false
    }

    struct ResolvedLyrics {
        let lyric: String
        let tlyric: String?
        let rlyric: String?
        let lxlyric: String?
        let yrc: String?
    }

    struct SourceCheckResult: Equatable {
        enum Status: Equatable {
            case available
            case unavailable
        }

        let status: Status
        let message: String
        let detail: String?

        var isAvailable: Bool { status == .available }
    }

    /// One resident JSContext per imported source script. Engines
    /// are created once and kept alive across resolves (script
    /// evaluation + `init` happen a single time per script
    /// version), so several sources can race in parallel and a
    /// pre-resolve never has to reload a script that playback is
    /// about to need. All engine state is main-actor isolated,
    /// matching the JSContext access pattern.
    @MainActor
    private final class SourceEngine {
        let sourceID: String
        let sourceName: String
        /// MD5 of script + version; a changed script gets a fresh
        /// engine (and a fresh capability cache entry).
        let fingerprint: String
        var context: JSContext?
        var key = ""
        /// Context creation is deferred past launch (see
        /// `scheduleDeferredCreation`): the engine exists and
        /// may already serve seeded capabilities, but the
        /// JSContext and script evaluation have not run yet.
        var creationPending = false
        var deferredCreationTask: Task<Void, Never>?
        var pendingSource: LXSourceStore.Source?
        var capabilities: [String: [String]] = [:]
        var qualityCapabilities: [String: [String]] = [:]
        /// Capabilities were seeded from the persisted cache, so
        /// requests may start before this launch's `init` lands.
        var capabilitiesFromCache = false
        /// `init` arrived (or the fallback timer fired / script
        /// evaluation failed): waiting callers may proceed.
        var initSettled = false
        var initFailedMessage: String?
        var initStartedAt = Date()
        var initElapsedMs: Double?
        var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
        var tasks: [String: URLSessionDataTask] = [:]
        /// Script HTTP requestKey -> the musicUrl call keys that
        /// were active when the script issued it. A race loser can
        /// cancel exactly the HTTP tasks it alone owns.
        var taskOwners: [String: Set<String>] = [:]
        var activeCallKeys: Set<String> = []
        var fallbackTask: Task<Void, Never>?
        var lastUsedAt = Date()

        init(sourceID: String, sourceName: String, fingerprint: String) {
            self.sourceID = sourceID
            self.sourceName = sourceName
            self.fingerprint = fingerprint
        }

        /// Ready means a live context with capabilities whose
        /// `init` has not settled as a failure. Seeded
        /// capabilities may serve before `init` lands, but a
        /// settled failure (script error, init timeout) must not
        /// keep answering from the stale seed forever.
        var isReady: Bool { context != nil && !capabilities.isEmpty && initFailedMessage == nil }
    }

    /// One (source engine x platform) contestant in a resolve.
    private struct RaceCandidate {
        let engine: SourceEngine
        let sourcePriority: Int
        let platform: String
        let isOwnPlatform: Bool
        let track: Track
        let supportedQualities: [String]
        /// Tiers the script itself declares for this platform
        /// (normalized, low-to-high). The step-down ladder walks
        /// these by actual response, so an incomplete per-song
        /// size table cannot cap playback at 128k.
        let declaredQualities: [String]
        /// Highest tier this candidate is asked for first (the
        /// requested tier capped by what it can serve, or the
        /// requested tier itself as an undeclared try).
        let baseTier: String
        /// Every tier this candidate may be asked for, normalized:
        /// `baseTier` plus the declared/supported tiers below it.
        let askableTiers: Set<String>
    }

    /// Sendable inputs for one race slot (one candidate asked for
    /// one tier). Slots run as main-actor tasks; only value types
    /// cross into them.
    private struct SlotRequest: Sendable {
        let candidateIndex: Int
        let sourceID: String
        let sourceName: String
        let sourcePriority: Int
        let platform: String
        let isOwnPlatform: Bool
        let track: Track
        let supportedQualities: [String]
        let declaredQualities: [String]
        let qualityCapabilities: [String: [String]]
        let tier: String
        let wantedRank: Int
        let baseTimeout: TimeInterval
        let allowInconsistencyRetry: Bool
        let excludingURLs: Set<String>
        let deadline: Date
    }

    private enum SlotOutcomeKind: Sendable {
        /// Effective (measured-first) tier meets the asked tier.
        case satisfied
        /// A playable URL below the asked tier; held as fallback.
        case downgraded
        /// A playable URL whose tier could not be determined.
        case unknownTier
        /// No usable URL from this slot.
        case failed
    }

    private struct SlotOutcome: Sendable {
        let candidateIndex: Int
        let kind: SlotOutcomeKind
        let url: URL?
        let effectiveQuality: String?
        let providerLabel: String?
        let measuredQuality: String?
        let platform: String
        let sourceName: String
        let sourcePriority: Int
        let isOwnPlatform: Bool
        let elapsedMs: Double
        let requestMs: Double
        let measureMs: Double
        let failureMessage: String?
        /// True only for thrown request errors: two identical
        /// thrown errors in a row mark a candidate dead (an
        /// invalid-URL / preview answer does not).
        let countsTowardDead: Bool
        /// The slot's ask timed out (after its one retry): two
        /// timeouts in one resolve bench the candidate for the
        /// remaining step-down phases so a slow script cannot
        /// burn every tier's slice.
        let timedOut: Bool
        let attemptLines: [String]
    }

    /// Collects race-slot outcomes on the main actor and releases
    /// the waiting tier step at the first decision point: a slot
    /// meeting the wanted tier wins at once; the first slot
    /// meeting the asked tier starts a short grace window for the
    /// rest to beat it; otherwise the step ends when every slot
    /// settled or the step deadline fired.
    @MainActor
    private final class RaceBox {
        private(set) var outcomes: [SlotOutcome] = []
        private var remaining: Int
        var continuation: CheckedContinuation<Void, Never>?
        private var finished = false
        /// First slot whose effective tier met the wanted tier.
        private(set) var instantWinner: SlotOutcome?
        var onFirstSatisfied: (() -> Void)?
        private var graceStarted = false

        init(count: Int) { remaining = count }

        func add(_ outcome: SlotOutcome, wantedRank: Int) {
            guard !finished else { return }
            outcomes.append(outcome)
            remaining -= 1
            if outcome.kind == .satisfied,
               let effective = outcome.effectiveQuality,
               LXUserAPIService.qualityRank(effective) >= wantedRank {
                instantWinner = outcome
                finish()
                return
            }
            if outcome.kind == .satisfied, !graceStarted {
                graceStarted = true
                onFirstSatisfied?()
            }
            if remaining <= 0 { finish() }
        }

        func finish() {
            guard !finished else { return }
            finished = true
            continuation?.resume()
            continuation = nil
        }
    }

    /// Per-resolve file-header measurement cache shared by the
    /// race slots (a URL measured once is never re-measured
    /// within the same resolve).
    @MainActor
    private final class MeasureCache {
        private var hits: [String: String] = [:]
        private var unreachable: Set<String> = []
        private var missed: Set<String> = []

        func measure(_ url: URL, duration: TimeInterval, timeout: TimeInterval) async -> RemoteAudioInspector.HeadMeasureResult {
            let key = url.absoluteString
            if let hit = hits[key] { return .tier(hit) }
            if unreachable.contains(key) { return .unreachable }
            if missed.contains(key) { return .inconclusive }
            let result = await RemoteAudioInspector.measure(of: url, duration: duration, timeout: timeout)
            switch result {
            case .tier(let tier): hits[key] = tier
            case .unreachable: unreachable.insert(key)
            case .inconclusive: missed.insert(key)
            }
            return result
        }
    }

    private enum ResolveOrigin: Sendable {
        case foreground
        case preResolve
        case download
    }

    private struct CachedResolve {
        let resolved: ResolvedURL
        let storedAt: Date
        let expiresAt: Date
    }

    @MainActor
    private final class InFlightResolve {
        let task: Task<ResolvedURL, Error>
        let origin: ResolveOrigin
        var foregroundWaiters = 0

        init(task: Task<ResolvedURL, Error>, origin: ResolveOrigin) {
            self.task = task
            self.origin = origin
        }
    }

    static let shared = LXUserAPIService()

    // Quality discovery must not hold the sheet open behind a dead source.
    // The actual playback resolver intentionally uses a longer timeout.
    private static let qualityProbeTimeout: TimeInterval = 1.8
    /// Per-source musicUrl request timeout inside a race: a hung
    /// source fails fast instead of holding playback for 20 s.
    private static let raceRequestTimeout: TimeInterval = 7
    /// A tier the source never declared is only a try.
    private static let undeclaredTryTimeout: TimeInterval = 3
    /// Hard cap on one foreground LX resolve; past it the caller
    /// falls back to the official route instead of waiting on.
    private static let foregroundResolveBudget: TimeInterval = 12
    /// Pre-resolves run while a song plays, so they may use more
    /// of the ladder before giving up. In the background the
    /// speculative race is capped sooner: a miss still falls
    /// back to the foreground budget at the track boundary,
    /// while a long multi-source race keeps the radio and JS
    /// engines awake for a track that may never be reached.
    private static let preResolveBudget: TimeInterval = 25
    private static let backgroundPreResolveBudget: TimeInterval = 16

    private static var currentPreResolveBudget: TimeInterval {
        UIApplication.shared.applicationState == .background
            ? backgroundPreResolveBudget
            : preResolveBudget
    }
    private static let downloadResolveBudget: TimeInterval = 20
    /// Cross-platform catalogue matching budget, overlapped with
    /// the own-platform race phase.
    private static let crossMatchBudget: TimeInterval = 2.5
    /// After the first slot meets the asked tier, the remaining
    /// slots get this long to beat it before the step decides.
    private static let raceGrace: TimeInterval = 0.8
    /// While nothing playable is held, race phases stop this
    /// long before the overall deadline so the step-down and
    /// last-resort phases always get a turn.
    private static let lastResortReserve: TimeInterval = 3.5
    /// Grace past the budget for the final 128k last-resort
    /// race when no playable URL has been found at all.
    private static let lastResortGrace: TimeInterval = 5
    /// A timed-out slot ask is retried once with up to this
    /// long a window: source scripts fan out to several
    /// backends sequentially (helloworld allows 10 s per
    /// backend), so a healthy-but-slow script legitimately
    /// needs longer than the first ask's cap.
    private static let slotRetryTimeout: TimeInterval = 12
    /// Inline file-header measurement cap when the script's
    /// label already meets the asked tier: fast CDNs answer
    /// inside it and keep the verified-first behaviour; a slow
    /// head no longer delays playback (the label starts the
    /// track, measurement settles the badge afterwards).
    private static let fastMeasureTimeout: TimeInterval = 1.0
    /// Resident engines kept alive; the least recently used idle
    /// engine beyond this is evicted.
    private static let maxResidentEngines = 6

    @ObservationIgnored private let session: URLSession
    /// Confirmed probe answers per song / platform / tier, so opening the picker again does not re-request them.
    @ObservationIgnored private var qualityProbeCache: [String: (value: String, at: Date)] = [:]
    @ObservationIgnored private var engines: [String: SourceEngine] = [:]
    /// The primary (user-selected) engine, mirrored into the
    /// published capability state for the settings UI.
    @ObservationIgnored private var loadedID: String?
    @ObservationIgnored private var preloadScript: String?
    @ObservationIgnored private var resolveCache: [String: CachedResolve] = [:]
    @ObservationIgnored private var inFlightResolves: [String: InFlightResolve] = [:]
    @ObservationIgnored private var preResolveKeys: Set<String> = []
    /// Catalogue matches per song/platform, so a cross-platform
    /// fallback does not re-search the same song every resolve.
    @ObservationIgnored private var matchCache: [String: (track: Track, at: Date)] = [:]
    @ObservationIgnored private var matchMissCache: [String: Date] = [:]
    /// File tiers measured in the background after playback
    /// already started on a script label, keyed by URL. Applied
    /// when the resolve lands in the cache (or patched into
    /// the cached entry directly) so the badge's verified tier
    /// stays truthful.
    @ObservationIgnored private var lateMeasuredByURL: [String: String] = [:]

    /// 小字典条数上限（build130 长时退化治理）：探针/
    /// 匹配/迟测缓存只读时判 TTL 不淘汰，长时运行
    /// 单调增长；写入时封顶 500 条（最旧先出）。
    private static let smallCacheCap = 500

    private func trimCache<Value>(_ cache: inout [String: Value], date: (Value) -> Date) {
        guard cache.count > Self.smallCacheCap else { return }
        let oldest = cache.sorted { date($0.value) < date($1.value) }
        for entry in oldest.prefix(cache.count - Self.smallCacheCap) {
            cache[entry.key] = nil
        }
    }
    private(set) var capabilities: [String: [String]] = [:]
    private(set) var qualityCapabilities: [String: [String]] = [:]
    private(set) var statusMessage = "未加载音源"
    /// Tiers the selected source declares for a platform it can serve (musicUrl). Checked whenever a source
    /// is loaded (switching sources, app launch) and remembered per source for the next launch.
    private(set) var sourceTierSupport: Set<String> = []
    private(set) var sourceSupportKnown = false
    /// Update notices raised by source scripts (`updateAlert`),
    /// keyed by source id. Cleared when the script changes or
    /// the source is deleted.
    private(set) var sourceUpdateNotices: [String: LXSourceUpdateNotice] = [:]

    /// A source script's `updateAlert` payload: the changelog
    /// text and, when the script provides one, the update link.
    struct LXSourceUpdateNotice: Equatable {
        let log: String
        let url: URL?
    }

    /// The bundled bridge script, read off the main actor at
    /// service creation so the first engine creation does not
    /// pay a synchronous file read. `loadPreloadScript` falls
    /// back to reading it inline if creation somehow wins the
    /// race.
    private final class PreloadScriptBox: @unchecked Sendable {
        private let lock = NSLock()
        private var script: String?

        var value: String? {
            lock.lock(); defer { lock.unlock() }
            return script
        }

        func store(_ script: String) {
            lock.lock(); defer { lock.unlock() }
            self.script = script
        }
    }

    @ObservationIgnored private let preloadScriptBox = PreloadScriptBox()

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
        let box = preloadScriptBox
        Task.detached(priority: .utility) {
            guard let preloadURL = Bundle.module.url(forResource: "LXUserAPIPreload", withExtension: "js"),
                  let preload = try? String(contentsOf: preloadURL, encoding: .utf8) else { return }
            box.store(preload)
        }
    }


    /// The tiers of ALL enabled sources together (playback tries them in turn), from what each one declared at its
    /// last check. Unknown until every enabled source has been checked once.
    func recomputeCombinedSupport() {
        let enabled = LXSourceStore.shared.playbackSources
        guard !enabled.isEmpty else {
            sourceTierSupport = []
            sourceSupportKnown = true
            return
        }
        var union = Set<String>()
        var allKnown = true
        for source in enabled {
            if let stored = UserDefaults.standard.array(forKey: "moumusic.lx.tierSupport.\(source.id)") as? [String] {
                union.formUnion(stored)
            } else {
                allKnown = false
            }
        }
        sourceTierSupport = union
        sourceSupportKnown = allKnown
    }

    /// Launch / "a source was enabled" check: load every enabled source once to read what it declares, then put
    /// the preferred one back.
    func refreshAllSourceSupport() {
        supportRefreshTask?.cancel()
        supportRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Warm every enabled source's resident engine once so
            // playback never pays script evaluation + init inline.
            // Engines stay alive afterwards; nothing is reloaded
            // back and forth.
            let enginesToWarm = LXSourceStore.shared.playbackSources.map { self.ensureEngine(for: $0) }
            await withTaskGroup(of: Void.self) { group in
                for engine in enginesToWarm {
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return }
                        // Warm-up must not force script evaluation
                        // onto the launch path; it waits for the
                        // deferred creation instead. A user
                        // enabling a source mid-session is already
                        // past the launch gate, so creation runs
                        // immediately there.
                        _ = await self.activate(engine, waitTime: 5, forceCreation: false)
                    }
                }
            }
            guard !Task.isCancelled else { return }
            if let preferred = LXSourceStore.shared.selectedSource, self.loadedID != preferred.id {
                self.load(preferred)
            }
            self.recomputeCombinedSupport()
            QualitySupport.normalizeSelection()
        }
    }

    @ObservationIgnored private var supportRefreshTask: Task<Void, Never>?

    func loadSelectedSource() {
        load(LXSourceStore.shared.selectedSource)
    }

    /// Load a provider only when a request actually needs one.  A user's
    /// imported JavaScript must not be evaluated while the app scene is
    /// launching.
    func ensureSelectedSourceLoaded() {
        let selectedID = LXSourceStore.shared.selectedID
        guard loadedID != selectedID || loadedID.flatMap({ engines[$0] }) == nil else { return }
        loadSelectedSource()
    }

    /// Makes `source` the primary engine (the one mirrored into
    /// the published capability state). Other sources' engines
    /// stay resident and keep serving in-flight requests:
    /// switching the primary no longer tears a script down.
    func load(_ source: LXSourceStore.Source?) {
        guard let source else {
            loadedID = nil
            capabilities = [:]
            qualityCapabilities = [:]
            statusMessage = "未选择音源"
            return
        }
        let engine = ensureEngine(for: source)
        loadedID = source.id
        mirrorPrimaryEngine(engine)
        // Sources deleted from the store lose their update
        // notices; the store calls `load` on every selection
        // change, so this is the reliable pruning point.
        let knownIDs = Set(LXSourceStore.shared.sources.map(\.id))
        sourceUpdateNotices = sourceUpdateNotices.filter { knownIDs.contains($0.key) }
        // Warm every enabled source's resident engine, not just
        // the selected one: a cold backup source otherwise pays
        // script evaluation + init inside the first foreground
        // resolve's budget. Warm-up waits for the deferred
        // creation, so launch stays off the script path, and
        // lightweight power-saving mode skips it entirely.
        refreshAllSourceSupport()
    }

    /// Returns the resident engine for `source`, creating it (and
    /// evaluating the script exactly once for this script
    /// version) when needed. A failed engine is recreated on the
    /// next call, matching the old reload-on-activate behaviour.
    private func ensureEngine(for source: LXSourceStore.Source) -> SourceEngine {
        let fingerprint = fingerprint(for: source)
        if let existing = engines[source.id] {
            // A creation-pending engine is the live engine for
            // this script version; a settled failure (no context,
            // or `init` reported an error / timed out) is
            // recreated, matching the old reload-on-activate
            // behaviour. A settled init failure must not keep
            // serving from seeded capabilities: its requests
            // would burn the full slot timeout every time.
            if existing.fingerprint == fingerprint,
               existing.creationPending
                || (existing.context != nil && existing.initFailedMessage == nil) {
                existing.lastUsedAt = Date()
                return existing
            }
            if existing.fingerprint != fingerprint {
                // The script changed: any update notice it raised
                // belongs to the old version.
                sourceUpdateNotices.removeValue(forKey: source.id)
            }
            teardownEngine(existing)
        }
        let engine = SourceEngine(sourceID: source.id, sourceName: source.name, fingerprint: fingerprint)
        engines[source.id] = engine
        seedCapabilitiesFromCache(engine)
        scheduleDeferredCreation(for: engine, source: source)
        evictIdleEnginesIfNeeded()
        return engine
    }

    /// Script fingerprints are recomputed on every engine
    /// lookup; MD5 over a full user script (often 100 KB+) on
    /// the main actor is wasted work when the script string is
    /// unchanged, so remember the last fingerprint per source
    /// and reuse it while script + version compare equal
    /// (string equality is a memcmp, far cheaper than hashing).
    @ObservationIgnored private var fingerprintCache: [String: (script: String, version: String, fingerprint: String)] = [:]

    private func fingerprint(for source: LXSourceStore.Source) -> String {
        if let cached = fingerprintCache[source.id],
           cached.script == source.script, cached.version == source.version {
            return cached.fingerprint
        }
        let fingerprint = md5Hex(source.script + "|" + source.version)
        fingerprintCache[source.id] = (source.script, source.version, fingerprint)
        return fingerprint
    }

    /// Defers JSContext creation + script evaluation until the
    /// first frame is on screen and the main actor is idle,
    /// so a cold start never evaluates user scripts on the
    /// first-frame path. A foreground resolve forces creation
    /// immediately through `activate(forceCreation:)`, so
    /// playback latency is unchanged; only the launch warm-up
    /// (source check, support refresh) waits. The resident
    /// engine, capability seeding and pre-parse behaviour are
    /// untouched — only the trigger timing moves.
    private func scheduleDeferredCreation(for engine: SourceEngine,
                                          source: LXSourceStore.Source) {
        engine.creationPending = true
        engine.pendingSource = source
        engine.deferredCreationTask = Task { @MainActor [weak self, weak engine] in
            // Wait for the first frame to be on screen (the
            // timing helper carries its own fallback), then a
            // short idle beat so script evaluation does not
            // hitch the first interactions.
            await StartupTiming.waitForFirstFrame()
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let engine else { return }
            self.performContextCreation(for: engine)
        }
    }

    private func performContextCreation(for engine: SourceEngine) {
        guard engine.creationPending, let source = engine.pendingSource else { return }
        engine.creationPending = false
        engine.pendingSource = nil
        engine.deferredCreationTask = nil
        createContext(for: engine, source: source)
    }

    /// Waits for a deferred creation to finish without forcing
    /// it earlier (launch warm-up paths).
    private func awaitCreation(of engine: SourceEngine) async {
        if let task = engine.deferredCreationTask {
            await task.value
        }
    }

    private func createContext(for engine: SourceEngine, source: LXSourceStore.Source) {
        engine.initStartedAt = Date()
        guard let preload = loadPreloadScript() else {
            engine.initSettled = true
            engine.initFailedMessage = "LX 预加载桥接文件不存在"
            if loadedID == engine.sourceID { statusMessage = engine.initFailedMessage ?? statusMessage }
            return
        }
        guard let js = JSContext() else {
            engine.initSettled = true
            engine.initFailedMessage = "LX JavaScript 运行环境初始化失败"
            if loadedID == engine.sourceID { statusMessage = engine.initFailedMessage ?? statusMessage }
            return
        }
        js.exceptionHandler = { _, exception in
            if let exception { print("[LX] JavaScript error: \(exception)") }
        }
        engine.context = js
        engine.key = UUID().uuidString
        installHostFunctions(in: js, engine: engine)
        js.evaluateScript(preload)
        if let exception = js.exception {
            engine.context = nil
            engine.initSettled = true
            engine.initFailedMessage = "LX 桥接加载失败：\(exception.toString())"
            if loadedID == engine.sourceID { statusMessage = engine.initFailedMessage ?? statusMessage }
            return
        }
        let setup = js.objectForKeyedSubscript("lx_setup")
        setup?.call(withArguments: [engine.key, source.id, source.name, source.description,
                                    source.version, source.author, source.homepage, source.script])
        if let exception = js.exception {
            engine.context = nil
            engine.initSettled = true
            engine.initFailedMessage = "LX 音源初始化失败：\(exception.toString())"
            if loadedID == engine.sourceID { statusMessage = engine.initFailedMessage ?? statusMessage }
            return
        }
        _ = js.evaluateScript(source.script)
        if let exception = js.exception {
            engine.context = nil
            engine.initSettled = true
            engine.initFailedMessage = "LX 音源脚本错误：\(exception.toString())"
            print("[LX] failed to load source \(source.name): \(exception)")
            if loadedID == engine.sourceID { statusMessage = engine.initFailedMessage ?? statusMessage }
            return
        }
        scheduleInitializationFallback(for: engine)
    }

    private func loadPreloadScript() -> String? {
        if let preloadScript { return preloadScript }
        if let preloaded = preloadScriptBox.value {
            preloadScript = preloaded
            return preloaded
        }
        guard let preloadURL = Bundle.module.url(forResource: "LXUserAPIPreload", withExtension: "js"),
              let preload = try? String(contentsOf: preloadURL, encoding: .utf8) else { return nil }
        preloadScript = preload
        return preload
    }

    private func teardownEngine(_ engine: SourceEngine) {
        engine.deferredCreationTask?.cancel()
        engine.deferredCreationTask = nil
        engine.creationPending = false
        engine.pendingSource = nil
        engine.fallbackTask?.cancel()
        engine.fallbackTask = nil
        engine.tasks.values.forEach { $0.cancel() }
        engine.tasks.removeAll()
        engine.taskOwners.removeAll()
        let staleRequests = engine.pending
        engine.pending.removeAll()
        staleRequests.values.forEach { $0.resume(throwing: LXError.noSource) }
        engine.context = nil
        if engines[engine.sourceID] === engine {
            engines.removeValue(forKey: engine.sourceID)
        }
    }

    private func evictIdleEnginesIfNeeded() {
        guard engines.count > Self.maxResidentEngines else { return }
        let idle = engines.values
            .filter { $0.sourceID != loadedID && $0.pending.isEmpty && !$0.creationPending }
            .sorted { $0.lastUsedAt < $1.lastUsedAt }
        for engine in idle where engines.count > Self.maxResidentEngines {
            teardownEngine(engine)
        }
    }

    /// Mirrors the primary engine into the published state the
    /// settings UI reads.
    private func mirrorPrimaryEngine(_ engine: SourceEngine) {
        capabilities = engine.capabilities
        qualityCapabilities = engine.qualityCapabilities
        if let failed = engine.initFailedMessage {
            statusMessage = failed
        } else if engine.isReady {
            let active = engine.capabilities
                .filter { !$0.value.isEmpty }
                .map { "\($0.key): \($0.value.joined(separator: ", "))" }
                .sorted()
            statusMessage = active.isEmpty
                ? "音源已加载，但没有可用接口"
                : "音源已加载（\(active.joined(separator: "；"))）"
        } else {
            statusMessage = "正在加载音源"
        }
    }

    // MARK: - Capability cache

    private func capabilityCacheKey(for engine: SourceEngine) -> String {
        "moumusic.lx.capabilities.\(engine.sourceID).\(engine.fingerprint)"
    }

    /// Seeds an engine with the capabilities its script declared
    /// last launch (same script fingerprint), so the first
    /// resolve does not wait for `init` before it can build
    /// candidates. The live `init` overwrites the seed when it
    /// lands.
    private func seedCapabilitiesFromCache(_ engine: SourceEngine) {
        guard let data = UserDefaults.standard.data(forKey: capabilityCacheKey(for: engine)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let caps = (object["capabilities"] as? [String: [String]]) ?? [:]
        let qualityCaps = (object["qualityCapabilities"] as? [String: [String]]) ?? [:]
        // A cache written by an older build may still carry
        // platforms the app no longer serves; drop them on seed.
        let supportedCaps = caps.filter { isSupportedScriptPlatform($0.key) }
        guard !supportedCaps.isEmpty else { return }
        engine.capabilities = supportedCaps
        engine.qualityCapabilities = qualityCaps.filter { isSupportedScriptPlatform($0.key) }
        engine.capabilitiesFromCache = true
    }

    private func persistCapabilities(of engine: SourceEngine) {
        let object: [String: Any] = [
            "capabilities": engine.capabilities,
            "qualityCapabilities": engine.qualityCapabilities,
        ]
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        UserDefaults.standard.set(data, forKey: capabilityCacheKey(for: engine))
    }

    func resolveMusicURL(for track: Track, quality: String,
                         excludingURLs: Set<String> = [],
                         forceThirdParty: Bool = false) async throws -> ResolvedURL {
        let sourceMode = SettingsManager.shared.playbackSourceMode
        if forceThirdParty {
            // 账号模式下用户允许非会员用第三方音源播放会员歌曲：不再回到官方账号（只会得到试听片段）。
            return try await resolveMusicURLAcrossSources(for: track, quality: quality, excludingURLs: excludingURLs)
        }
        if sourceMode == .official {
            let platform = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? ""
            // am/dz/ytm stay listed as legacy strings
            // (build132): stored tracks from the removed
            // sources have no account route and must fall
            // through to the LX / cross-match chain below
            // instead of failing the account guard.
            if !["kg", "kw", "am", "dz", "ytm"].contains(platform) {
                guard hasAuthenticatedAccount(for: track) else {
                    throw LXError.sourceUnavailable("请先登录对应平台账号，并选择该平台歌曲")
                }
                return try await resolveOfficialMusicURL(for: track, quality: quality)
            }
            // build131: search-only sources have no account
            // route; fall through to the direct-link /
            // cross-match / preview chain below even in
            // official mode.
        }

        // build131: search-only sources with an anonymous
        // full-track stream (Kugou direct link, Kuwo
        // placeholder-verified link) resolve before the LX
        // race — the track's own playable source first.
        if let direct = await resolveSearchSourceDirectURL(
            for: track, quality: quality, excludingURLs: excludingURLs) {
            return direct
        }

        // Automatic mode follows the same rule as the player and download
        // manager: try the matching account source first, reject preview-only
        // URLs, then fall back to the enabled LX sources.
        // Source first (fast), the account only when the sources cannot deliver.
        do {
            return try await resolveMusicURLAcrossSources(
                for: track,
                quality: quality,
                excludingURLs: excludingURLs
            )
        } catch {
            if sourceMode == .automatic, hasAuthenticatedAccount(for: track),
               let official = try? await resolveOfficialMusicURL(for: track, quality: quality) {
                return official
            }
            // build131 tail of the chain: cross-platform
            // match onto an anonymous/official stream, then
            // a clearly labelled 30-second preview. Only
            // when both miss does the original error surface
            // as the honest unplayable result.
            if let matched = await resolveCrossPlatformFallback(
                for: track, quality: quality, excludingURLs: excludingURLs) {
                return matched
            }
            if let preview = await resolvePreviewFallback(
                for: track, excludingURLs: excludingURLs) {
                return preview
            }
            throw error
        }
    }

    /// Anonymous full-track stream for search-only sources
    /// (build131): Kugou's direct link and Kuwo's
    /// placeholder-verified link. Returns nil for every
    /// other platform and whenever the source has no
    /// playable answer (VIP wall, placeholder, network).
    private func resolveSearchSourceDirectURL(
        for track: Track, quality: String, excludingURLs: Set<String>
    ) async -> ResolvedURL? {
        let platform = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? ""
        let direct: (url: URL, quality: String)?
        switch platform {
        case "kg":
            direct = await KugouCatalogClient.playURL(
                hash: track.sourceMetadata["hash"] ?? "",
                albumID: track.sourceMetadata["albumId"],
                albumAudioID: track.sourceMetadata["albumAudioID"],
                hashFlac: track.sourceMetadata["hashflac"],
                quality: quality)
        case "kw":
            direct = await KuwoCatalogClient.playURL(
                rid: track.sourceMetadata["copyrightId"]
                    ?? track.sourceMetadata["songmid"] ?? "",
                durationMS: track.durationMS)
        default:
            return nil
        }
        guard let direct, !excludingURLs.contains(direct.url.absoluteString) else { return nil }
        DiagnosticLogStore.shared.append(
            level: .info, category: platform == "kg" ? "酷狗" : "酷我",
            message: "匿名直链取流 → \(direct.quality)",
            detail: "《\(track.name)》请求档=\(quality) 返回档=\(direct.quality)")
        return ResolvedURL(url: direct.url, quality: direct.quality, platform: platform)
    }

    /// Cross-platform tail (build131): match the same
    /// recording on another platform (the #130 matcher
    /// rules) and stream it from there — anonymous Kugou /
    /// Kuwo first, then a signed-in NetEase / QQ account.
    private func resolveCrossPlatformFallback(
        for track: Track, quality: String, excludingURLs: Set<String>
    ) async -> ResolvedURL? {
        let own = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? ""
        for candidate in [LXCatalogPlatform.kg, .kw, .wy, .tx]
        where candidate.rawValue != own {
            let matched = await LXCatalogService.matchingTrack(track, on: candidate.rawValue)
            guard let matched else {
                continue
            }
            if candidate == .kg || candidate == .kw {
                if let direct = await resolveSearchSourceDirectURL(
                    for: matched, quality: quality, excludingURLs: excludingURLs) {
                    return direct
                }
                continue
            }
            guard hasAuthenticatedAccount(for: matched),
                  let official = try? await resolveOfficialMusicURL(for: matched, quality: quality),
                  !excludingURLs.contains(official.url.absoluteString) else {
                continue
            }
            return ResolvedURL(url: official.url, quality: official.quality,
                               platform: candidate.rawValue,
                               providerLabel: official.providerLabel,
                               measuredQuality: official.measuredQuality)
        }
        return nil
    }

    /// Last resort (build131): the 30-second preview,
    /// labelled as such (quality "preview" renders as
    /// 试听 in the player). Only the track's own stored
    /// preview URL is used (legacy am/dz tracks keep
    /// theirs); the cross-platform preview match was
    /// removed with those sources in build132.
    private func resolvePreviewFallback(
        for track: Track, excludingURLs: Set<String>
    ) async -> ResolvedURL? {
        guard let raw = track.sourceMetadata["previewURL"],
              let url = URL(string: raw),
              !excludingURLs.contains(url.absoluteString) else { return nil }
        return ResolvedURL(url: url, quality: "preview",
                           platform: canonicalPlatform(track.source ?? track.sourceMetadata["source"]),
                           providerLabel: "preview")
    }

    /// Download resolution follows the imported LX sources only, for
    /// every platform including NetEase: the enabled sources race
    /// per tier and the first verified answer wins. Downloads
    /// never fall back to an official account chain; when every
    /// imported source fails, the download fails with the same
    /// error the playback resolver would surface.
    func resolveDownloadURL(for track: Track, quality: String) async throws -> ResolvedURL {
        try await resolveMusicURLAcrossSources(for: track, quality: quality, excludingURLs: [],
                                               origin: .download)
    }

    /// Resolves through an authenticated provider account when that provider
    /// exposes an official full-track URL. It never bypasses VIP checks or
    /// manufactures a URL when the account is not entitled to play the track.
    private func resolveOfficialMusicURL(for track: Track, quality: String) async throws -> ResolvedURL {
        switch canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy" {
        case "tx":
            guard let cookie = QQMusicSessionStore.shared.cookie,
                  QQMusicSessionStore.shared.isLoggedIn else {
                throw LXError.sourceUnavailable("QQ 音乐账号未登录")
            }
            let songMid = track.sourceMetadata["songmid"] ?? String(track.id)
            var lastError: Error?
            // Step down tier by tier from the requested tier; a
            // downgraded answer is kept as best-so-far while lower
            // tiers are still asked (never jump straight to 128k).
            let requestedTier = AudioQuality(rawValue: quality) ?? AudioQuality(lxType: quality) ?? .standard
            let candidates = AudioQuality.allCases.drop { $0 != requestedTier }
            var best: ResolvedURL?
            var attemptedTokens = Set<String>()
            for candidate in candidates {
                if let best, Self.qualityRank(best.quality) >= Self.qualityRank(candidate.lxType) { break }
                let token = Self.requestedToken(for: candidate.rawValue)
                guard attemptedTokens.insert(token).inserted else { continue }
                do {
                    let audio = try await QQMusicAPI.shared.musicURL(
                        songMid: songMid,
                        mediaMid: track.sourceMetadata["strMediaMid"]?.isEmpty == false
                            ? track.sourceMetadata["strMediaMid"]
                            : track.sourceMetadata["media_mid"],
                        quality: token,
                        cookie: cookie
                    )
                    let resolved = ResolvedURL(url: audio.url, quality: audio.quality)
                    let satisfied = Self.qualityRank(audio.quality) >= Self.qualityRank(candidate.lxType)
                    DiagnosticLogStore.shared.append(level: satisfied ? .info : .warning, category: "QQ 音乐", message: "取流 \(token) → \(audio.quality)", detail: "《\(track.name)》请求档=\(candidate.lxType) 返回档=\(audio.quality) 结果=\(satisfied ? "命中" : "降级返回，保留为兜底并继续逐档下探")")
                    if satisfied { return resolved }
                    if best == nil || Self.qualityRank(resolved.quality) > Self.qualityRank(best?.quality ?? "") {
                        best = resolved
                    }
                } catch {
                    lastError = error
                    DiagnosticLogStore.shared.append(level: .warning, category: "QQ 音乐", message: "取流 \(token) 失败", detail: "《\(track.name)》请求档=\(candidate.lxType) 结果=\(error.localizedDescription)，继续逐档下探")
                }
            }
            if let best { return best }
            throw lastError ?? LXError.sourceUnavailable("QQ 音乐账号没有可用音质")
        default:
            break
        }

        let requested = AudioQuality(rawValue: quality)
            ?? AudioQuality(lxType: quality)
            ?? .standard
        // Official account source: MeloX's playback chain (requested tier
        // first, then lower tiers, skipping tiers the song has no file
        // for; trial-marked answers never count as a source).
        let data = try await NeteaseAPI.officialPlaybackURL(for: track, quality: requested)
        guard let data,
              let rawURL = data.url,
              let url = URL(string: rawURL.replacingOccurrences(of: "http://", with: "https://")),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw LXError.sourceUnavailable("官方账号没有返回可播放地址")
        }
        if data.freeTrialInfo != nil {
            throw LXError.sourceUnavailable("官方账号只返回试听片段")
        }
        if data.time > 0, track.duration > 0 {
            let returnedDuration = TimeInterval(data.time) / 1000
            let minimumFullLength = max(45, track.duration * 0.65)
            if returnedDuration < minimumFullLength {
                throw LXError.sourceUnavailable("官方账号只返回试听片段（返回时长 \(Int(returnedDuration))s / 歌曲时长 \(Int(track.duration))s）")
            }
        }
        return ResolvedURL(
            url: url,
            quality: NeteaseAPI.officialQuality(for: data)?.lxType ?? "unknown"
        )
    }

    private func hasAuthenticatedAccount(for track: Track) -> Bool {
        switch canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy" {
        case "tx":
            return QQMusicSessionStore.shared.isLoggedIn && QQMusicSessionStore.shared.cookie != nil
        case "wy":
            return MeloXNeteaseDirectClient.shared.isLoggedIn
        default:
            return false
        }
    }


    // MARK: - Resolve cache, coalescing and pre-resolve

    /// Cache identity for one resolve: song + requested tier +
    /// the enabled source set (script fingerprints included, so
    /// editing a script invalidates its cached answers).
    private func resolveCacheKey(for track: Track, quality: String) -> String {
        let wanted = Self.normalizedQuality(Self.requestedToken(for: quality))
        let signature = LXSourceStore.shared.playbackSources
            .map { "\($0.id):\(fingerprint(for: $0))" }
            .joined(separator: ",")
        return "\(track.playbackKey)|\(wanted)|\(signature)"
    }

    private func cachedResolve(forKey key: String, excludingURLs: Set<String>) -> ResolvedURL? {
        guard let entry = resolveCache[key] else { return nil }
        guard Date() < entry.expiresAt else {
            resolveCache.removeValue(forKey: key)
            return nil
        }
        guard !excludingURLs.contains(entry.resolved.url.absoluteString) else { return nil }
        var hit = entry.resolved
        hit.fromCache = true
        return hit
    }

    /// Rebuilds a resolved URL with a measured tier as its
    /// verified quality (`quality` is immutable on the value).
    private func applyingMeasured(_ measured: String, to resolved: ResolvedURL) -> ResolvedURL {
        ResolvedURL(url: resolved.url, quality: measured, platform: resolved.platform,
                    providerLabel: resolved.providerLabel, measuredQuality: measured,
                    fromCache: resolved.fromCache, fromPreResolve: resolved.fromPreResolve)
    }

    private func storeInResolveCache(_ resolved: ResolvedURL, forKey key: String) {
        let now = Date()
        var stored = resolved
        if stored.measuredQuality == nil,
           let late = lateMeasuredByURL[resolved.url.absoluteString] {
            stored = applyingMeasured(late, to: resolved)
        }
        resolveCache[key] = CachedResolve(resolved: stored, storedAt: now,
                                          expiresAt: now.addingTimeInterval(Self.cacheTTL(for: resolved.url)))
        if resolveCache.count > 200 {
            resolveCache = resolveCache.filter { $0.value.expiresAt > now }
        }
        if resolveCache.count > Self.smallCacheCap {
            // build130：过期过滤后仍超限时按到期时间
            // 淘汰最早到期的（直链本就短命）。
            let oldest = resolveCache.sorted { $0.value.expiresAt < $1.value.expiresAt }
            for entry in oldest.prefix(resolveCache.count - Self.smallCacheCap) {
                resolveCache[entry.key] = nil
            }
        }
    }

    /// Conservative URL lifetime: a signed expiry in the query
    /// wins (minus a safety margin, clamped); otherwise eight
    /// minutes. Signed CDN links commonly live minutes to hours,
    /// so an unlabelled link is never trusted for long.
    private static func cacheTTL(for url: URL) -> TimeInterval {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = components.queryItems {
            for item in items {
                let name = item.name.lowercased()
                guard ["expire", "expires", "exp", "deadline", "expiretime", "expire_time",
                       "expire_at", "expires_at", "valid_until"].contains(name),
                      let raw = item.value, let value = Double(raw), value > 1_000_000_000 else { continue }
                // Epoch seconds vs milliseconds: current epoch
                // seconds are ~1.7e9, milliseconds ~1.7e12.
                let epoch = value > 10_000_000_000 ? value / 1000 : value
                let remaining = epoch - Date().timeIntervalSince1970 - 60
                if remaining > 0 { return min(max(remaining, 60), 1800) }
                // A recognised expiry that has already passed (or
                // passes within the safety margin) must not fall
                // through to the default TTL: the link is dead or
                // about to die, so keep it only long enough for
                // the imminent start, never for minutes.
                return 30
            }
        }
        return 300
    }

    /// Entry point shared by playback and downloads. Serves the
    /// resolve cache, coalesces concurrent resolves of the same
    /// song+tier onto one race (a foreground resolve joining a
    /// pre-resolve promotes it instead of duplicating work), and
    /// bounds the foreground wait so a slow source set falls back
    /// to the official route instead of stalling playback.
    private func resolveMusicURLAcrossSources(for track: Track, quality: String,
                                              excludingURLs: Set<String>,
                                              origin: ResolveOrigin = .foreground) async throws -> ResolvedURL {
        let all = LXSourceStore.shared.playbackSources
        guard !all.isEmpty else { throw LXError.noSource }
        let normalized = track.normalizedForLXPlayback()
        let key = resolveCacheKey(for: normalized, quality: quality)
        if let hit = cachedResolve(forKey: key, excludingURLs: excludingURLs) {
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 解析提速",
                message: "《\(normalized.name)》解析缓存命中",
                detail: "档位：\(hit.quality)　实测：\(hit.measuredQuality ?? "未测出")　来源：\(origin == .preResolve ? "预解析" : "前台")　缓存年龄：\(Int(Date().timeIntervalSince(resolveCache[key]?.storedAt ?? Date()))) 秒"
            )
            return hit
        }
        // An exclusion list (preview/bad-URL retries) changes the
        // answer, so those resolves run their own race instead of
        // joining a plain one.
        guard excludingURLs.isEmpty else {
            let resolved = try await resolveAcrossSourcesCore(
                for: normalized, quality: quality, excludingURLs: excludingURLs,
                sources: all, budget: Self.foregroundResolveBudget, origin: origin)
            storeInResolveCache(resolved, forKey: key)
            return resolved
        }
        let (entry, isNew) = startResolve(for: normalized, quality: quality, key: key, origin: origin)
        if origin != .preResolve {
            entry.foregroundWaiters += 1
        }
        defer {
            if origin != .preResolve {
                entry.foregroundWaiters -= 1
            }
            // Only the creator retires the entry: a foreground
            // caller that timed out waiting on a promoted
            // pre-resolve must not orphan the still-running race
            // (its result still lands in the cache, and the next
            // caller should keep coalescing onto it).
            if isNew, inFlightResolves[key] === entry {
                inFlightResolves.removeValue(forKey: key)
            }
        }
        if !isNew {
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 解析提速",
                message: "《\(normalized.name)》合并到进行中的解析",
                detail: "进行中解析来源：\(entry.origin == .preResolve ? "预解析" : "前台")　本次来源：\(origin == .preResolve ? "预解析" : "前台")"
            )
        }
        if entry.origin == .preResolve, origin != .preResolve {
            // Promoted pre-resolve: the foreground wait keeps its
            // own cap even though the background race may run
            // longer; on timeout the race continues and its result
            // still lands in the cache for the next attempt.
            var promoted = try await awaitResolve(entry.task, timeout: Self.foregroundResolveBudget)
            promoted.fromPreResolve = true
            return promoted
        }
        return try await entry.task.value
    }

    private func startResolve(for track: Track, quality: String, key: String,
                              origin: ResolveOrigin) -> (InFlightResolve, Bool) {
        if let existing = inFlightResolves[key] {
            return (existing, false)
        }
        let sources = LXSourceStore.shared.playbackSources
        let budget: TimeInterval
        switch origin {
        case .foreground: budget = Self.foregroundResolveBudget
        case .preResolve: budget = Self.currentPreResolveBudget
        case .download: budget = Self.downloadResolveBudget
        }
        let task = Task<ResolvedURL, Error> { @MainActor [weak self] in
            guard let self else { throw LXError.noSource }
            let resolved = try await self.resolveAcrossSourcesCore(
                for: track, quality: quality, excludingURLs: [],
                sources: sources, budget: budget, origin: origin)
            self.storeInResolveCache(resolved, forKey: key)
            return resolved
        }
        let entry = InFlightResolve(task: task, origin: origin)
        inFlightResolves[key] = entry
        return (entry, true)
    }

    private func awaitResolve(_ task: Task<ResolvedURL, Error>, timeout: TimeInterval) async throws -> ResolvedURL {
        try await withThrowingTaskGroup(of: ResolvedURL.self) { group in
            group.addTask { try await task.value }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw LXError.requestTimedOut
            }
            guard let result = try await group.next() else { throw LXError.requestTimedOut }
            group.cancelAll()
            return result
        }
    }

    /// Background-resolves the upcoming tracks so a track change
    /// finds the direct link already in the cache. Called with
    /// the next one or two queue entries (each with the tier its
    /// start will request) whenever the queue or the playing
    /// track changes; pre-resolves for tracks that left the
    /// upcoming window are cancelled.
    func preResolve(entries: [(track: Track, quality: String)]) {
        guard !LXSourceStore.shared.playbackSources.isEmpty else {
            cancelAllPreResolves()
            return
        }
        var wantedKeys = Set<String>()
        for entry in entries {
            let track = entry.track
            let quality = entry.quality
            let normalized = track.normalizedForLXPlayback()
            let key = resolveCacheKey(for: normalized, quality: quality)
            wantedKeys.insert(key)
            if cachedResolve(forKey: key, excludingURLs: []) != nil {
                DiagnosticLogStore.shared.append(
                    level: .info, category: "LX 解析提速",
                    message: "《\(normalized.name)》预解析跳过（缓存已就绪）",
                    detail: "档位：\(Self.normalizedQuality(Self.requestedToken(for: quality)))"
                )
                continue
            }
            let (entry, isNew) = startResolve(for: normalized, quality: quality, key: key, origin: .preResolve)
            if isNew {
                preResolveKeys.insert(key)
                DiagnosticLogStore.shared.append(
                    level: .info, category: "LX 解析提速",
                    message: "《\(normalized.name)》预解析开始",
                    detail: "档位：\(Self.normalizedQuality(Self.requestedToken(for: quality)))　预算：\(Int(Self.currentPreResolveBudget)) 秒"
                )
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        let resolved = try await entry.task.value
                        DiagnosticLogStore.shared.append(
                            level: .info, category: "LX 解析提速",
                            message: "《\(normalized.name)》预解析完成",
                            detail: "档位：\(resolved.quality)　实测：\(resolved.measuredQuality ?? "未测出")　已入缓存"
                        )
                    } catch is CancellationError {
                        DiagnosticLogStore.shared.append(
                            level: .info, category: "LX 解析提速",
                            message: "《\(normalized.name)》预解析已取消（队列变化）",
                            detail: "该曲已不在即将播放窗口内"
                        )
                    } catch {
                        DiagnosticLogStore.shared.append(
                            level: .warning, category: "LX 解析提速",
                            message: "《\(normalized.name)》预解析失败",
                            detail: "\(error.localizedDescription)（切到该曲时将前台重试）"
                        )
                    }
                    self.preResolveKeys.remove(key)
                    if self.inFlightResolves[key] === entry {
                        self.inFlightResolves.removeValue(forKey: key)
                    }
                }
            }
        }
        for key in preResolveKeys where !wantedKeys.contains(key) {
            cancelPreResolve(forKey: key)
        }
    }

    /// A foreground resolve for `trackKey` is starting: stale
    /// pre-resolves for other tracks stop competing for the
    /// sources, while a matching pre-resolve is left running to
    /// be promoted by coalescing.
    func prioritizeForeground(trackKey: String) {
        for key in preResolveKeys where !key.hasPrefix(trackKey + "|") {
            cancelPreResolve(forKey: key)
        }
    }

    func cancelAllPreResolves() {
        for key in Array(preResolveKeys) {
            cancelPreResolve(forKey: key)
        }
    }

    private func cancelPreResolve(forKey key: String) {
        preResolveKeys.remove(key)
        guard let entry = inFlightResolves[key], entry.origin == .preResolve,
              entry.foregroundWaiters == 0 else { return }
        entry.task.cancel()
        inFlightResolves.removeValue(forKey: key)
    }

    /// Records one race-slot outcome into the shared
    /// performance store (the settings UI's statistics and
    /// this resolver's ordering/timeout tiering read it back).
    private func recordSlotResult(sourceID: String, success: Bool, durationMs: Int) {
        LXSourcePerformanceStore.shared.record(sourceID: sourceID, success: success, durationMs: durationMs)
    }

    /// First-ask timeout for a source's slot: sources with a
    /// poor record fail fast so the race moves on; everyone
    /// else gets the standard window (the timeout retry still
    /// grants a longer second window).
    private func slotTimeout(forSourceID sourceID: String) -> TimeInterval {
        guard let stat = LXSourcePerformanceStore.shared.stat(for: sourceID),
              stat.attempts >= 3 else {
            return Self.raceRequestTimeout
        }
        if stat.successRate < 0.5 { return 4 }
        if stat.averageDurationMs > 5000 { return Self.raceRequestTimeout }
        return 6
    }

    /// Orders candidates by proven performance after tier:
    /// higher success rate first, then lower average slot
    /// time. Sources without enough samples keep user priority.
    private func perfRank(forSourceID sourceID: String) -> (rate: Double, averageMs: Double) {
        guard let stat = LXSourcePerformanceStore.shared.stat(for: sourceID),
              stat.attempts >= 3 else { return (0.5, 3000) }
        return (stat.successRate, min(stat.averageDurationMs, 60_000))
    }

    /// Measures a URL's file tier in the background after a
    /// slot already won on its script label, then patches the
    /// verified tier into the resolve cache (and the per-song
    /// log) so the badge never keeps a contradicted label.
    private func scheduleBackgroundMeasure(url: URL, duration: TimeInterval, trackName: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch await RemoteAudioInspector.measure(of: url, duration: duration, timeout: 5) {
            case .tier(let measured):
                self.lateMeasuredByURL[url.absoluteString] = measured
                if self.lateMeasuredByURL.count > Self.smallCacheCap {
                    // 无时间戳的迟测表超限整表清空（条目
                    // 只是徽标修正，丢了最多回退脚本标注）。
                    self.lateMeasuredByURL.removeAll()
                }
                if self.lateMeasuredByURL.count > 100 {
                    self.lateMeasuredByURL = Dictionary(uniqueKeysWithValues: Array(self.lateMeasuredByURL.suffix(50)))
                }
                for (key, entry) in self.resolveCache where entry.resolved.url == url {
                    self.resolveCache[key] = CachedResolve(
                        resolved: self.applyingMeasured(measured, to: entry.resolved),
                        storedAt: entry.storedAt,
                        expiresAt: entry.expiresAt)
                }
                DiagnosticLogStore.shared.append(
                    level: .info, category: "音源请求",
                    message: "《\(trackName)》后台文件实测完成：\(measured)",
                    detail: "地址主机：\(url.host ?? "-")　已校正缓存中的验证档位")
            case .unreachable:
                // Playback started on the label, but the link
                // is dead: drop it from the resolve cache so
                // the next play does not reuse it. The current
                // playback failure path re-resolves with the
                // URL rejected.
                let evicted = self.resolveCache.filter { $0.value.resolved.url == url }.map(\.key)
                for key in evicted { self.resolveCache.removeValue(forKey: key) }
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音源请求",
                    message: "《\(trackName)》后台实测发现地址不可达",
                    detail: "地址主机：\(url.host ?? "-")　已清除 \(evicted.count) 条解析缓存")
            case .inconclusive:
                break
            }
        }
    }

    // MARK: - Racing resolve core

    /// Resolves through every enabled LX source. Candidates
    /// (source x platform) race per tier: the song's own platform
    /// first, then the other platforms (their catalogue matches
    /// run concurrently with the own-platform phase), then the
    /// step-down tiers best-first. Within a tier the first
    /// verified answer at the wanted tier wins at once; a
    /// downgraded answer is held as fallback while lower tiers
    /// are asked explicitly, exactly like the sequential ladder
    /// did. Acceptance always runs on the file-measured tier
    /// when one could be read.
    private func resolveAcrossSourcesCore(for track: Track, quality: String,
                                          excludingURLs: Set<String>,
                                          sources playbackSources: [LXSourceStore.Source],
                                          budget: TimeInterval,
                                          origin: ResolveOrigin) async throws -> ResolvedURL {
        guard !playbackSources.isEmpty else { throw LXError.noSource }
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(budget)
        let primaryPlatform = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        let globalWanted = Self.normalizedQuality(Self.requestedToken(for: quality))
        let globalWantedRank = Self.qualityRank(globalWanted)
        var failures: [String] = []
        var attempts: [String] = []
        var downgradedFallback: ResolvedURL?
        var fallbackRank = -1
        var deadCandidates = Set<Int>()
        var exhaustedCandidates = Set<Int>()
        /// Per-candidate slot timeouts this resolve: two bench
        /// the candidate for later step-down phases.
        var timeoutCounts: [Int: Int] = [:]
        /// URLs proved dead during this resolve join the
        /// caller's exclusions for every later phase.
        var resolveExcludes = excludingURLs
        var lastFailureByCandidate: [Int: String] = [:]
        var bestRankByCandidate: [Int: Int] = [:]
        let measureCache = MeasureCache()
        var winner: SlotOutcome?
        var winnerPhase = ""
        var raceMs = 0.0
        var measureMsTotal = 0.0

        func logAttemptSummary(final: String) {
            DiagnosticLogStore.shared.append(
                level: .info, category: "音源请求",
                message: "《\(track.name)》LX 逐档下探结果：\(final)",
                detail: "所选档：\(globalWanted)\n尝试：\(attempts.isEmpty ? "无" : attempts.joined(separator: "；"))\n各槽失败：\(failures.isEmpty ? "无" : failures.joined(separator: "；"))\n最终档：\(final)"
            )
        }

        // Phase 0: warm every engine concurrently. Resident
        // engines with seeded capabilities answer at once; only a
        // cold script pays its one-time init here.
        let initStartedAt = Date()
        var readyEngines: [(priority: Int, engine: SourceEngine)] = []
        let enginesToWarm = playbackSources.enumerated().map { (priority: $0.offset, engine: ensureEngine(for: $0.element)) }
        await withTaskGroup(of: (Int, SourceEngine?).self) { group in
            for item in enginesToWarm {
                group.addTask { @MainActor [weak self] in
                    guard let self else { return (item.priority, nil) }
                    let ready = await self.activate(item.engine, waitTime: 5)
                    return (item.priority, ready ? item.engine : nil)
                }
            }
            for await (priority, engine) in group {
                if let engine {
                    readyEngines.append((priority, engine))
                } else {
                    let reason = enginesToWarm.first(where: { $0.priority == priority })?
                        .engine.initFailedMessage ?? "音源引擎未就绪"
                    failures.append("\(playbackSources[priority].name)：\(reason)")
                }
            }
        }
        readyEngines.sort { $0.priority < $1.priority }
        let initMs = Date().timeIntervalSince(initStartedAt) * 1000
        let residentNote = initMs < 50 ? "引擎常驻/能力缓存命中" : "含冷启动初始化"


        // Catalogue matches for the cross platforms run from the
        // start, overlapped with the own-platform phase below.
        let crossPlatforms = Set(readyEngines.flatMap {
            sourceCandidates(capabilities: $0.engine.capabilities, for: track, action: "musicUrl")
        }).subtracting([primaryPlatform]).sorted()
        let matchStartedAt = Date()
        let matchTask = Task { @MainActor [weak self] in
            guard let self else { return [String: Track]() }
            return await self.matchedTracks(for: track, platforms: crossPlatforms)
        }

        func finish(winner outcome: SlotOutcome, phase: String) -> ResolvedURL {
            // runPhase guards url/quality before a winner reaches here;
            // stay defensive so a future path cannot trap on nil.
            let resolved = ResolvedURL(url: outcome.url ?? URL(fileURLWithPath: "/dev/null"),
                                       quality: outcome.effectiveQuality ?? quality,
                                       platform: outcome.platform,
                                       providerLabel: outcome.providerLabel,
                                       measuredQuality: outcome.measuredQuality)
            logAttemptSummary(final: resolved.quality)
            self.logResolveTiming(track: track, origin: origin, initMs: initMs, initNote: residentNote,
                             matchMs: Date().timeIntervalSince(matchStartedAt) * 1000,
                             raceMs: raceMs, measureMs: measureMsTotal,
                             totalMs: Date().timeIntervalSince(startedAt) * 1000,
                             winner: "\(outcome.sourceName)/\(outcome.platform)（\(phase)，槽耗时 \(Int(outcome.elapsedMs))ms）",
                             finalQuality: resolved.quality)
            return resolved
        }

        // Own-platform candidates need no matching; build them
        // (and their QQ song-tier tables) right away.
        let ownCandidates = await buildCandidates(
            engines: readyEngines, track: track, primaryPlatform: primaryPlatform,
            quality: quality, matchedTracks: [:], ownOnly: true, failures: &failures)
        var candidates = ownCandidates
        var anyCandidate = !candidates.isEmpty

        // Runs one race phase over the given candidate indices at
        // the given tier per candidate, then folds the outcomes
        // into the fallback/dead bookkeeping. Returns the winning
        // outcome when a slot satisfied its asked tier.
        func runPhase(indices: [Int], tierFor: (RaceCandidate) -> String?, phaseName: String,
                      phaseDeadline: Date? = nil, includeTimedOut: Bool = false) async -> SlotOutcome? {
            // While nothing playable is held, phases keep a
            // reserve before the overall deadline so the
            // step-down / last-resort phases always get a turn:
            // a slow high-tier ask must not starve the low tier
            // that would have succeeded.
            let effectiveDeadline = phaseDeadline
                ?? (downgradedFallback == nil && winner == nil
                    ? min(deadline, max(Date().addingTimeInterval(4),
                                        deadline.addingTimeInterval(-Self.lastResortReserve)))
                    : deadline)
            var requests: [SlotRequest] = []
            for index in indices {
                let candidate = candidates[index]
                guard let tier = tierFor(candidate) else { continue }
                let tierRank = Self.qualityRank(tier)
                if let best = bestRankByCandidate[index], best >= tierRank { continue }
                // A candidate that already timed out twice this
                // resolve sits out the remaining step-down
                // phases: its backend chain is slow at every
                // tier, and re-asking it only burns each tier's
                // slice. The 128k last resort still includes it.
                if !includeTimedOut, (timeoutCounts[index] ?? 0) >= 2 { continue }
                // 失败记忆 bench（Coda 借鉴 #3）：同歌同源
                // 同平台跨轮次失败达阈值的候选在早期阶段
                // 跳过，128k 兜底（includeTimedOut）仍
                // 可尝试；成功即清除记忆。
                if !includeTimedOut,
                   LXFailureMemoryStore.shared.isBenched(
                       sourceID: candidate.engine.sourceID,
                       platform: candidate.platform,
                       trackKey: track.playbackKey) { continue }
                let undeclaredTry = !candidate.supportedQualities.isEmpty
                    && !candidate.declaredQualities.contains(tier)
                requests.append(SlotRequest(
                    candidateIndex: index,
                    sourceID: candidate.engine.sourceID,
                    sourceName: candidate.engine.sourceName,
                    sourcePriority: candidate.sourcePriority,
                    platform: candidate.platform,
                    isOwnPlatform: candidate.isOwnPlatform,
                    track: candidate.track,
                    supportedQualities: candidate.supportedQualities,
                    declaredQualities: candidate.declaredQualities,
                    qualityCapabilities: candidate.engine.qualityCapabilities,
                    tier: tier,
                    wantedRank: globalWantedRank,
                    baseTimeout: undeclaredTry
                        ? Self.undeclaredTryTimeout
                        : self.slotTimeout(forSourceID: candidate.engine.sourceID),
                    allowInconsistencyRetry: candidate.isOwnPlatform && tierRank >= globalWantedRank,
                    excludingURLs: resolveExcludes,
                    deadline: effectiveDeadline
                ))
            }
            guard !requests.isEmpty else { return nil }
            let phaseStartedAt = Date()
            let outcomes = await self.raceSlots(requests, measureCache: measureCache)
            raceMs += Date().timeIntervalSince(phaseStartedAt) * 1000
            var phaseWinner: SlotOutcome?
            for outcome in outcomes {
                attempts.append(contentsOf: outcome.attemptLines)
                measureMsTotal += outcome.measureMs
                let candidate = candidates[outcome.candidateIndex]
                // 任一可播放结果（满足/降级/未知档）都
                // 清除该候选的失败记忆（Coda 借鉴 #3）。
                if outcome.kind != .failed {
                    LXFailureMemoryStore.shared.recordSuccess(
                        sourceID: candidate.engine.sourceID,
                        platform: candidate.platform,
                        trackKey: track.playbackKey)
                }
                switch outcome.kind {
                case .satisfied:
                    guard let url = outcome.url, let effective = outcome.effectiveQuality else { continue }
                    let resolved = ResolvedURL(url: url, quality: effective, platform: outcome.platform,
                                               providerLabel: outcome.providerLabel,
                                               measuredQuality: outcome.measuredQuality)
                    let rank = Self.qualityRank(effective)
                    bestRankByCandidate[outcome.candidateIndex] = max(bestRankByCandidate[outcome.candidateIndex] ?? -1, rank)
                    if rank >= globalWantedRank {
                        winnerPhase = phaseName
                        return outcome
                    }
                    if phaseWinner == nil || Self.isBetter(outcome, than: phaseWinner!) {
                        phaseWinner = outcome
                    }
                    if rank > fallbackRank {
                        downgradedFallback = resolved
                        fallbackRank = rank
                    }
                case .downgraded:
                    guard let url = outcome.url, let effective = outcome.effectiveQuality else { continue }
                    let resolved = ResolvedURL(url: url, quality: effective, platform: outcome.platform,
                                               providerLabel: outcome.providerLabel,
                                               measuredQuality: outcome.measuredQuality)
                    let rank = Self.qualityRank(effective)
                    bestRankByCandidate[outcome.candidateIndex] = max(bestRankByCandidate[outcome.candidateIndex] ?? -1, rank)
                    if rank > fallbackRank {
                        downgradedFallback = resolved
                        fallbackRank = rank
                    }
                    failures.append("\(candidate.engine.sourceName)/\(candidate.platform): returned \(effective), not \(requests.first(where: { $0.candidateIndex == outcome.candidateIndex })?.tier ?? "?")")
                case .unknownTier:
                    guard let url = outcome.url else { continue }
                    if downgradedFallback == nil {
                        downgradedFallback = ResolvedURL(url: url, quality: "unknown", platform: outcome.platform,
                                                         providerLabel: outcome.providerLabel,
                                                         measuredQuality: outcome.measuredQuality)
                    }
                    // The source does not label its tiers: lower
                    // asks would only repeat the unknown answer.
                    exhaustedCandidates.insert(outcome.candidateIndex)
                case .failed:
                    let message = outcome.failureMessage ?? "failed"
                    failures.append("\(candidate.engine.sourceName)/\(candidate.platform): \(message)")
                    if outcome.timedOut {
                        timeoutCounts[outcome.candidateIndex, default: 0] += 1
                    }
                    if let url = outcome.url {
                        resolveExcludes.insert(url.absoluteString)
                    }
                    if outcome.countsTowardDead {
                        if lastFailureByCandidate[outcome.candidateIndex] == message {
                            deadCandidates.insert(outcome.candidateIndex)
                        }
                        lastFailureByCandidate[outcome.candidateIndex] = message
                        LXFailureMemoryStore.shared.recordFailure(
                            sourceID: candidate.engine.sourceID,
                            platform: candidate.platform,
                            trackKey: track.playbackKey)
                    }
                }
            }
            if let phaseWinner {
                winnerPhase = phaseName
            }
            return phaseWinner
        }

        // Phase A: own platform at each candidate's base tier.
        winner = await runPhase(indices: Array(candidates.indices), tierFor: { $0.baseTier }, phaseName: "本平台竞速")
        if let winner, Self.qualityRank(winner.effectiveQuality ?? "") >= globalWantedRank {
            return finish(winner: winner, phase: "本平台竞速")
        }

        // Phase B: cross platforms at their base tiers. Matches
        // had the whole own-platform phase to land; whatever is
        // still missing after the match budget is skipped. The
        // phase runs whenever the own platform did not already
        // satisfy the wanted tier: a downgraded own-platform
        // answer must not cancel the cross platforms' chance at
        // the wanted tier.
        let ownWinnerRank = winner.map { Self.qualityRank($0.effectiveQuality ?? "") } ?? -1
        if ownWinnerRank < globalWantedRank, !crossPlatforms.isEmpty,
           Date() < deadline.addingTimeInterval(-1) {
            let matched = await awaitMatches(matchTask, budget: Self.crossMatchBudget, startedAt: matchStartedAt)
            let crossCandidates = await buildCandidates(
                engines: readyEngines, track: track, primaryPlatform: primaryPlatform,
                quality: quality, matchedTracks: matched, ownOnly: false, failures: &failures)
            let crossStart = candidates.count
            candidates.append(contentsOf: crossCandidates)
            anyCandidate = anyCandidate || !crossCandidates.isEmpty
            let phaseBeforeCross = winnerPhase
            // The cross race gets at most half the remaining
            // budget: it is a full alternative, but the
            // step-down phases behind it still need slices.
            let crossDeadline = min(deadline,
                                    Date().addingTimeInterval(max(2, deadline.timeIntervalSinceNow * 0.5)))
            if let crossWinner = await runPhase(indices: Array(crossStart..<candidates.count),
                                                tierFor: { $0.baseTier }, phaseName: "跨平台竞速",
                                                phaseDeadline: crossDeadline) {
                if Self.qualityRank(crossWinner.effectiveQuality ?? "") >= globalWantedRank {
                    return finish(winner: crossWinner, phase: "跨平台竞速")
                }
                if winner == nil || Self.isBetter(crossWinner, than: winner!) {
                    winner = crossWinner
                } else {
                    winnerPhase = phaseBeforeCross
                }
            }
        } else {
            matchTask.cancel()
        }

        // Step-down phases: every lower tier any candidate can
        // still be asked for, best first. They run whenever the
        // best held answer is below the wanted tier — a
        // below-wanted phase winner must not cancel another
        // candidate's chance at a tier between the two. A tier
        // that cannot beat the held best is skipped, and holding
        // a playable fallback past six seconds ends the descent
        // (the sequential ladder's soft cap, kept).
        let heldBestRank = max(fallbackRank, winner.map { Self.qualityRank($0.effectiveQuality ?? "") } ?? -1)
        if heldBestRank < globalWantedRank {
            let stepTiers = Self.qualityOrder.reversed().filter { tier in
                Self.qualityRank(tier) < globalWantedRank
                    && Self.qualityRank(tier) > heldBestRank
                    && candidates.contains { $0.askableTiers.contains(tier) && Self.qualityRank(tier) < Self.qualityRank($0.baseTier) }
            }
            for (tierIndex, tier) in stepTiers.enumerated() {
                if Task.isCancelled { break }
                let currentBest = max(fallbackRank, winner.map { Self.qualityRank($0.effectiveQuality ?? "") } ?? -1)
                if Self.qualityRank(tier) <= currentBest { continue }
                if downgradedFallback != nil, Date().timeIntervalSince(startedAt) > 6 { break }
                if Date() >= deadline { break }
                let indices = candidates.indices.filter { index in
                    let candidate = candidates[index]
                    return candidate.askableTiers.contains(tier)
                        && Self.qualityRank(tier) < Self.qualityRank(candidate.baseTier)
                        && !deadCandidates.contains(index)
                        && !exhaustedCandidates.contains(index)
                }
                guard !indices.isEmpty else { continue }
                // Slice the remaining budget across the tiers
                // still to try: one slow tier (a script timing
                // out at atmos) must not starve flac/320k/128k
                // behind it.
                let tiersLeft = stepTiers.count - tierIndex
                let slice = max(1.2, deadline.timeIntervalSinceNow / Double(tiersLeft))
                let stepDeadline = min(deadline, Date().addingTimeInterval(slice))
                let stepWinner = await runPhase(indices: indices, tierFor: { _ in tier },
                                                phaseName: "逐档下探 \(tier)", phaseDeadline: stepDeadline)
                if let stepWinner,
                   winner == nil || Self.isBetter(stepWinner, than: winner!) {
                    winner = stepWinner
                }
                if let winner, Self.qualityRank(winner.effectiveQuality ?? "") >= globalWantedRank { break }
            }
        }

        // Last resort: nothing playable yet. One final race at
        // the lowest tier every candidate can be asked for,
        // dead-marked candidates included, with a short grace
        // past the budget — a slow high-tier chain must never
        // turn into "cannot play" when a plain 128k ask would
        // have succeeded.
        if winner == nil, downgradedFallback == nil, !Task.isCancelled, !candidates.isEmpty {
            let graceDeadline = max(deadline, Date().addingTimeInterval(Self.lastResortGrace))
            let lastIndices = candidates.indices.filter {
                candidates[$0].askableTiers.contains("128k") && !exhaustedCandidates.contains($0)
            }
            if !lastIndices.isEmpty {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音源请求",
                    message: "《\(track.name)》高档解析未果，最后一轮 128k 兜底",
                    detail: "所选档：\(globalWanted)　已耗时：\(String(format: "%.1f", Date().timeIntervalSince(startedAt))) 秒　候选：\(lastIndices.count) 个")
                winner = await runPhase(indices: lastIndices, tierFor: { _ in "128k" },
                                        phaseName: "128k 兜底", phaseDeadline: graceDeadline,
                                        includeTimedOut: true)
            }
        }

        if let winner {
            return finish(winner: winner, phase: winnerPhase)
        }
        if let downgradedFallback {
            logAttemptSummary(final: downgradedFallback.quality)
            logResolveTiming(track: track, origin: origin, initMs: initMs, initNote: residentNote,
                             matchMs: Date().timeIntervalSince(matchStartedAt) * 1000,
                             raceMs: raceMs, measureMs: measureMsTotal,
                             totalMs: Date().timeIntervalSince(startedAt) * 1000,
                             winner: "兜底（\(downgradedFallback.platform ?? primaryPlatform)）",
                             finalQuality: downgradedFallback.quality)
            return downgradedFallback
        }
        logAttemptSummary(final: "无可用音源")
        logResolveTiming(track: track, origin: origin, initMs: initMs, initNote: residentNote,
                         matchMs: Date().timeIntervalSince(matchStartedAt) * 1000,
                         raceMs: raceMs, measureMs: measureMsTotal,
                         totalMs: Date().timeIntervalSince(startedAt) * 1000,
                         winner: "无", finalQuality: "无")
        if Task.isCancelled { throw CancellationError() }
        if !anyCandidate && failures.isEmpty {
            throw LXError.sourceUnavailable("No enabled LX source exposes musicUrl")
        }
        throw LXError.resolveFailed(failures)

    }

    /// Tie-break between two satisfying outcomes: higher tier,
    /// then the song's own platform, then source priority, then
    /// faster slot.
    private static func isBetter(_ lhs: SlotOutcome, than rhs: SlotOutcome) -> Bool {
        let leftRank = qualityRank(lhs.effectiveQuality ?? "")
        let rightRank = qualityRank(rhs.effectiveQuality ?? "")
        if leftRank != rightRank { return leftRank > rightRank }
        if lhs.isOwnPlatform != rhs.isOwnPlatform { return lhs.isOwnPlatform }
        if lhs.sourcePriority != rhs.sourcePriority { return lhs.sourcePriority < rhs.sourcePriority }
        return lhs.elapsedMs < rhs.elapsedMs
    }

    private func logResolveTiming(track: Track, origin: ResolveOrigin, initMs: Double, initNote: String,
                                  matchMs: Double, raceMs: Double, measureMs: Double, totalMs: Double,
                                  winner: String, finalQuality: String) {
        let originName: String
        switch origin {
        case .foreground: originName = "前台"
        case .preResolve: originName = "预解析"
        case .download: originName = "下载"
        }
        DiagnosticLogStore.shared.append(
            level: .info, category: "LX 解析提速",
            message: "《\(track.name)》解析耗时 \(String(format: "%.2f", totalMs / 1000)) 秒 → \(finalQuality)",
            detail: [
                "来源：\(originName)",
                "脚本初始化：\(Int(initMs))ms（\(initNote)）",
                "跨平台匹配：\(Int(matchMs))ms（与本平台竞速重叠）",
                "竞速请求：\(Int(raceMs))ms",
                "文件头实测：\(Int(measureMs))ms（各槽并行，含重叠）",
                "胜出：\(winner)",
                "总耗时：\(Int(totalMs))ms",
            ].joined(separator: "\n")
        )
    }

    /// Builds race candidates for the ready engines. With
    /// `ownOnly` only the song's own platform is built (no
    /// catalogue matching needed); otherwise only the cross
    /// platforms present in `matchedTracks`. QQ song-tier
    /// tables are fetched concurrently.
    private func buildCandidates(engines readyEngines: [(priority: Int, engine: SourceEngine)],
                                 track: Track, primaryPlatform: String, quality: String,
                                 matchedTracks: [String: Track], ownOnly: Bool,
                                 failures: inout [String]) async -> [RaceCandidate] {
        // Resolve the request track per platform first.
        var platformTracks: [String: Track] = [:]
        if ownOnly {
            platformTracks[primaryPlatform] = track
        } else {
            platformTracks = matchedTracks
        }
        // QQ publishes which files a song really has: fetch
        // that table concurrently (one lookup per platform).
        var songTiersByPlatform: [String: Set<String>] = [:]
        let tierPlatforms = platformTracks.keys.filter { $0 == "tx" }
        if !tierPlatforms.isEmpty {
            await withTaskGroup(of: (String, Set<String>?).self) { group in
                for platform in tierPlatforms {
                    guard let requestTrack = platformTracks[platform] else { continue }
                    group.addTask { @MainActor in
                        (platform, await PlatformQualityInfo.shared.tiers(for: requestTrack))
                    }
                }
                for await (platform, tiers) in group {
                    if let tiers { songTiersByPlatform[platform] = tiers }
                }
            }
        }

        var candidates: [RaceCandidate] = []
        for (priority, engine) in readyEngines {
            let platforms = sourceCandidates(capabilities: engine.capabilities, for: track, action: "musicUrl")
            if platforms.isEmpty {
                if ownOnly { failures.append("\(engine.sourceName): no musicUrl platform") }
                continue
            }
            for platform in platforms {
                if (platform == primaryPlatform) != ownOnly { continue }
                guard let requestTrack = platformTracks[platform] else {
                    failures.append("\(engine.sourceName)/\(platform): track not found")
                    continue
                }
                var supported = supportedQualityNamesForPlayback(for: requestTrack, platform: platform,
                                                                 qualityCapabilities: engine.qualityCapabilities)
                let songTiers = songTiersByPlatform[platform]
                if let songTiers, !songTiers.isEmpty {
                    supported = Self.qualityOrder.filter(songTiers.contains)
                }
                if platform == "tx" {
                    let table = songTiers.map { "平台文件表：" + Self.qualityOrder.filter($0.contains).joined(separator: "、") } ?? "平台文件表读取失败"
                    DiagnosticLogStore.shared.append(level: .info, category: "音质表", message: "\(platform) 《\(requestTrack.name)》", detail: table)
                }
                // The script's own declaration is the ladder
                // playback steps down. `supported` additionally
                // intersects the per-song size table, which can be
                // incomplete (a song whose metadata only carries a
                // 128k size would otherwise be capped at 128k
                // without ever asking for more). QQ's song
                // file table is exact, so it still caps it.
                let declared = Self.qualityOrder.filter { tier in
                    engine.qualityCapabilities[platform, default: []]
                        .map { Self.normalizedQuality($0) }
                        .contains(tier)
                }
                // Capabilities not known yet (source still loading,
                // quality list not refreshed): ask for the tier the
                // user chose instead of silently falling back to
                // 128k.
                var baseTier: String
                if let songTiers, !songTiers.isEmpty {
                    baseTier = Self.lxQuality(for: quality, supported: supported)
                } else if !declared.isEmpty {
                    baseTier = Self.lxQuality(for: quality, supported: declared)
                } else {
                    baseTier = supported.isEmpty
                        ? Self.normalizedQuality(Self.requestedToken(for: quality))
                        : Self.lxQuality(for: quality, supported: supported)
                }
                // Only NetEase's protocol table lists the top
                // tiers; other platforms stop at Hi-Res there. A
                // script may still serve more, so ask for the tier
                // the user chose anyway; if it refuses, the
                // step-down phases fall back to what it declares.
                let wanted = Self.normalizedQuality(Self.requestedToken(for: quality))
                if platform != "wy", !supported.isEmpty, songTiers == nil,
                   Self.qualityRank(wanted) > Self.qualityRank(baseTier) {
                    baseTier = wanted
                }
                let ladder = !declared.isEmpty
                    ? declared
                    : (supported.isEmpty ? Self.qualityOrder : supported)
                var askable = Set(ladder.map(Self.normalizedQuality).filter {
                    Self.qualityRank($0) >= 0 && Self.qualityRank($0) < Self.qualityRank(baseTier)
                })
                askable.insert(baseTier)
                // QQ's file table is exact: a tier the
                // table does not list (e.g. atmos on a song
                // whose files stop at flac) cannot be served,
                // and asking for it only burns a step-down
                // slice. NetEase tables are not exact, so wy
                // keeps the script's full ladder.
                if let songTiers, !songTiers.isEmpty {
                    askable.formIntersection(songTiers.union([baseTier]))
                }
                candidates.append(RaceCandidate(
                    engine: engine,
                    sourcePriority: priority,
                    platform: platform,
                    isOwnPlatform: platform == primaryPlatform,
                    track: requestTrack,
                    supportedQualities: supported,
                    declaredQualities: declared,
                    baseTier: baseTier,
                    askableTiers: askable
                ))
            }
        }
        candidates.sort {
            let leftQuality = Self.qualityRank($0.baseTier)
            let rightQuality = Self.qualityRank($1.baseTier)
            if leftQuality != rightQuality { return leftQuality > rightQuality }
            let leftPerf = perfRank(forSourceID: $0.engine.sourceID)
            let rightPerf = perfRank(forSourceID: $1.engine.sourceID)
            if leftPerf.rate != rightPerf.rate { return leftPerf.rate > rightPerf.rate }
            if leftPerf.averageMs != rightPerf.averageMs { return leftPerf.averageMs < rightPerf.averageMs }
            return $0.sourcePriority < $1.sourcePriority
        }
        return candidates
    }

    /// Catalogue matches for every cross platform, concurrently,
    /// with a session cache (matches are stable; misses retry
    /// after a short negative-cache window).
    private func matchedTracks(for track: Track, platforms: [String]) async -> [String: Track] {
        guard !platforms.isEmpty else { return [:] }
        var result: [String: Track] = [:]
        var toFetch: [String] = []
        for platform in platforms {
            let key = "\(track.playbackKey)|\(platform)"
            if let hit = matchCache[key], Date().timeIntervalSince(hit.at) < 1800 {
                result[platform] = hit.track
            } else if let missedAt = matchMissCache[key], Date().timeIntervalSince(missedAt) < 30 {
                continue
            } else {
                toFetch.append(platform)
            }
        }
        guard !toFetch.isEmpty else { return result }
        await withTaskGroup(of: (String, Track?).self) { group in
            for platform in toFetch {
                group.addTask { @MainActor in
                    (platform, await LXCatalogService.matchingTrack(track, on: platform))
                }
            }
            for await (platform, matched) in group {
                let key = "\(track.playbackKey)|\(platform)"
                if let matched {
                    result[platform] = matched
                    matchCache[key] = (matched, Date())
                    trimCache(&matchCache) { $0.at }
                    matchMissCache.removeValue(forKey: key)
                } else {
                    matchMissCache[key] = Date()
                    trimCache(&matchMissCache) { $0 }
                }
            }
        }
        return result
    }

    private func awaitMatches(_ matchTask: Task<[String: Track], Never>,
                              budget: TimeInterval, startedAt: Date) async -> [String: Track] {
        // Matches had the own-platform phase to land, but that
        // phase usually outlasts the match budget: measuring
        // the budget from the match start discarded matches
        // that had already completed. Grant the budget from
        // now instead — a completed match returns at once, an
        // in-flight one gets the remaining window.
        _ = startedAt
        return await withTaskGroup(of: [String: Track].self) { group in
            group.addTask { await matchTask.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
                return [:]
            }
            let first = await group.next() ?? [:]
            group.cancelAll()
            if first.isEmpty { matchTask.cancel() }
            return first
        }
    }

    /// Runs the slots of one tier step concurrently and returns
    /// their outcomes at the box's decision point. Losing slots
    /// are cancelled, which drops their pending script requests
    /// and the HTTP tasks they alone own.
    private func raceSlots(_ requests: [SlotRequest], measureCache: MeasureCache) async -> [SlotOutcome] {
        guard !requests.isEmpty else { return [] }
        let box = RaceBox(count: requests.count)
        var slotTasks: [Task<Void, Never>] = []
        var timerTasks: [Task<Void, Never>] = []
        // Slots self-limit against their own deadlines
        // (request + one timeout retry + measurement), so the
        // step ends at the latest slot deadline.
        let stepDeadline = requests.map(\.deadline).max()
            ?? Date().addingTimeInterval(Self.raceRequestTimeout + 2.5)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            box.continuation = continuation
            box.onFirstSatisfied = { [weak box] in
                timerTasks.append(Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(Self.raceGrace * 1_000_000_000))
                    box?.finish()
                })
            }
            for request in requests {
                slotTasks.append(Task { @MainActor [weak self] in
                    guard let self else {
                        box.add(SlotOutcome(candidateIndex: request.candidateIndex, kind: .failed, url: nil,
                                            effectiveQuality: nil, providerLabel: nil, measuredQuality: nil,
                                            platform: request.platform, sourceName: request.sourceName,
                                            sourcePriority: request.sourcePriority, isOwnPlatform: request.isOwnPlatform,
                                            elapsedMs: 0, requestMs: 0, measureMs: 0,
                                            failureMessage: "resolver gone", countsTowardDead: false,
                                            timedOut: false, attemptLines: []),
                                wantedRank: request.wantedRank)
                        return
                    }
                    let outcome = await self.runSlot(request, measureCache: measureCache)
                    box.add(outcome, wantedRank: request.wantedRank)
                })
            }
            let waitSeconds = max(0.1, stepDeadline.timeIntervalSinceNow)
            timerTasks.append(Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
                box.finish()
            })
        }
        slotTasks.forEach { $0.cancel() }
        timerTasks.forEach { $0.cancel() }
        return box.outcomes
    }

    /// One candidate asked for one tier: request, validate,
    /// verify against the file header, and (for the own-platform
    /// wanted tier) retry an inconsistent downgrade twice, like
    /// the sequential ladder did. The measured tier is the truth;
    /// the script's label is only a claim.
    private func runSlot(_ request: SlotRequest, measureCache: MeasureCache) async -> SlotOutcome {
        let slotStartedAt = Date()
        var attemptLines: [String] = []
        var requestMs = 0.0
        var measureMs = 0.0

        func outcome(kind: SlotOutcomeKind, url: URL? = nil, effective: String? = nil,
                     providerLabel: String? = nil, measured: String? = nil,
                     failure: String? = nil, countsTowardDead: Bool = false,
                     timedOut: Bool = false) -> SlotOutcome {
            let result = SlotOutcome(candidateIndex: request.candidateIndex, kind: kind, url: url,
                        effectiveQuality: effective, providerLabel: providerLabel,
                        measuredQuality: measured, platform: request.platform,
                        sourceName: request.sourceName, sourcePriority: request.sourcePriority,
                        isOwnPlatform: request.isOwnPlatform,
                        elapsedMs: Date().timeIntervalSince(slotStartedAt) * 1000,
                        requestMs: requestMs, measureMs: measureMs,
                        failureMessage: failure, countsTowardDead: countsTowardDead,
                        timedOut: timedOut, attemptLines: attemptLines)
            // A slot cancelled because another slot already
            // won is not a source failure; recording it would
            // punish every losing source in every race.
            if failure != "cancelled" {
                recordSlotResult(sourceID: request.sourceID, success: kind != .failed,
                                 durationMs: Int(result.elapsedMs))
            }
            return result
        }

        guard let engine = engines[request.sourceID], engine.context != nil else {
            return outcome(kind: .failed,
                           failure: engines[request.sourceID]?.initFailedMessage ?? "音源引擎未就绪")
        }

        func remainingTimeout(cap: TimeInterval) -> TimeInterval {
            min(cap, max(0.5, request.deadline.timeIntervalSinceNow))
        }

        struct AskResult {
            let url: URL
            let label: String
            let rawLabel: String?
            let measured: String?
            let effective: String
            /// The label met the ask but the file head did not
            /// answer inside the fast cap: playback starts on
            /// the label and a background measurement settles
            /// the verified tier (badge + cache) afterwards.
            let measurePending: Bool
        }

        func askOnce(timeoutCap: TimeInterval) async throws -> AskResult {
            let judgeableTiers = Array(Set(request.declaredQualities + request.supportedQualities + [request.tier]))
            let requestStartedAt = Date()
            let response = try await self.request(
                engine: engine,
                source: request.platform,
                action: "musicUrl",
                info: [
                    "type": self.protocolQualityToken(request.tier, platform: request.platform,
                                                 qualityCapabilities: request.qualityCapabilities),
                    "musicInfo": self.musicInfo(
                        for: request.track,
                        platform: request.platform,
                        qualities: request.supportedQualities.isEmpty
                            ? ["128k", "320k", "flac", "flac24bit"] : request.supportedQualities,
                        qualityCapabilities: request.qualityCapabilities
                    )
                ],
                timeout: remainingTimeout(cap: timeoutCap)
            )
            requestMs += Date().timeIntervalSince(requestStartedAt) * 1000
            guard let (url, data) = Self.audioURLAndData(from: response) else {
                throw SlotAskError.invalidURL
            }
            guard !request.excludingURLs.contains(url.absoluteString) else {
                throw SlotAskError.previewExcluded
            }
            if let data, Self.isPreviewResponse(data, expectedDuration: request.track.duration) {
                throw SlotAskError.previewResponse
            }
            let label = data.map { Self.resolvedQuality(data: $0, requested: request.tier, available: judgeableTiers) } ?? "unknown"
            let rawLabel = data.flatMap { ($0["type"] as? String) ?? ($0["quality"] as? String) ?? ($0["format"] as? String) }
            // Measurement overlap: when the script's label
            // already meets the asked tier, only a fast head
            // read blocks the slot; a slow CDN head settles the
            // badge in the background instead of delaying the
            // first sound. When the label falls short (or is
            // unknown), the full measurement still runs inline
            // because it can upgrade the answer.
            let labelMeetsAsk = Self.qualityRank(label) >= Self.qualityRank(request.tier)
            let measureCap: TimeInterval = labelMeetsAsk ? Self.fastMeasureTimeout : 2.5
            let measureStartedAt = Date()
            let measureResult = await measureCache.measure(url, duration: request.track.duration,
                                                           timeout: remainingTimeout(cap: measureCap))
            measureMs += Date().timeIntervalSince(measureStartedAt) * 1000
            switch measureResult {
            case .tier(let tier):
                return AskResult(url: url, label: label, rawLabel: rawLabel, measured: tier,
                                 effective: tier, measurePending: false)
            case .unreachable:
                // The head probe proved the link dead; winning
                // on the label would hand AVPlayer a URL it
                // rejects, costing a full playback-failure
                // re-resolve. Fail the slot here instead.
                throw SlotAskError.deadURL(url)
            case .inconclusive:
                return AskResult(url: url, label: label, rawLabel: rawLabel, measured: nil,
                                 effective: label, measurePending: labelMeetsAsk)
            }
        }

        /// One ask plus a single longer retry on timeout. The
        /// script's own in-flight dedup means the retry joins
        /// the work the first ask started (its HTTP tasks were
        /// cancelled, so it moves on to its next backend)
        /// instead of duplicating it.
        func askWithTimeoutRetry() async throws -> AskResult {
            do {
                return try await askOnce(timeoutCap: request.baseTimeout)
            } catch {
                guard case LXError.requestTimedOut = error,
                      !Task.isCancelled, Date() < request.deadline else { throw error }
                attemptLines.append("\(request.platform)/\(request.tier)：首问超时，长窗口重试")
                return try await askOnce(timeoutCap: Self.slotRetryTimeout)
            }
        }

        func logAsk(_ ask: AskResult, retry: Bool) {
            attemptLines.append("\(request.platform)/\(request.tier)\(retry ? "重试" : "")→标签\(ask.label)/实测\(ask.measured ?? "未测出")/采用\(ask.effective)")
            DiagnosticLogStore.shared.append(level: .info, category: "音源请求", message: "\(request.platform) 请求 \(request.tier)\(retry ? " 重试" : "") → 采用 \(ask.effective)", detail: "音源：\(request.sourceName)　竞速槽\n请求档：\(request.tier)（协议 \(protocolQualityToken(request.tier, platform: request.platform, qualityCapabilities: request.qualityCapabilities))）\n脚本返回标签：\(ask.rawLabel ?? "无")（判定 \(ask.label)）\n文件实测档：\(ask.measured ?? "无法读取")\n最终采用档：\(ask.effective)")
        }

        do {
            var best = try await askWithTimeoutRetry()
            logAsk(best, retry: false)
            // The same song can come back as Atmos on one request
            // and as FLAC on the next (the source itself is
            // inconsistent). Before settling for a lower tier,
            // ask for the requested one again a couple of times.
            if request.allowInconsistencyRetry,
               Self.qualityRank(best.effective) < request.wantedRank {
                for _ in 0..<2 {
                    if Task.isCancelled || Date() >= request.deadline { break }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard let again = try? await askOnce(timeoutCap: request.baseTimeout) else { continue }
                    logAsk(again, retry: true)
                    if Self.qualityRank(again.effective) > Self.qualityRank(best.effective) {
                        best = again
                    }
                    if Self.qualityRank(best.effective) >= request.wantedRank { break }
                }
            }
            if best.measurePending {
                scheduleBackgroundMeasure(url: best.url, duration: request.track.duration,
                                          trackName: request.track.name)
            }
            if best.effective == "unknown" {
                DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(request.platform) 请求 \(request.tier) 返回档位不明", detail: "音源：\(request.sourceName)　竞速槽　结果：保留为兜底（播放时以文件实测/文件头判定）")
                return outcome(kind: .unknownTier, url: best.url, effective: best.effective,
                               providerLabel: best.rawLabel ?? best.label, measured: best.measured)
            }
            let kind: SlotOutcomeKind = Self.qualityRank(best.effective) >= Self.qualityRank(request.tier)
                ? .satisfied : .downgraded
            if kind == .downgraded {
                DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(request.platform) 请求 \(request.tier) 返回 \(best.effective)，低于所选档", detail: "音源：\(request.sourceName)　竞速槽　脚本标签：\(best.label)　文件实测：\(best.measured ?? "无法读取")　结果：保留为兜底，继续逐档下探")
            }
            return outcome(kind: kind, url: best.url, effective: best.effective,
                           providerLabel: best.rawLabel ?? best.label, measured: best.measured)
        } catch let askError as SlotAskError {
            attemptLines.append("\(request.platform)/\(request.tier)：\(askError.attemptText)")
            DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(request.platform) 请求 \(request.tier) 失败", detail: "音源：\(request.sourceName)　竞速槽　原因：\(askError.detailText)，继续逐档下探")
            if case .deadURL(let dead) = askError {
                return outcome(kind: .failed, url: dead, failure: askError.failureText)
            }
            return outcome(kind: .failed, failure: askError.failureText)
        } catch is CancellationError {
            return outcome(kind: .failed, failure: "cancelled")
        } catch {
            attemptLines.append("\(request.platform)/\(request.tier)：失败（\(error.localizedDescription)）")
            DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(request.platform) 请求 \(request.tier) 失败", detail: "音源：\(request.sourceName)　竞速槽　\(error.localizedDescription)")
            // Only a script-thrown error marks a candidate dead
            // after two identical repeats. A timeout means the
            // script's backend chain is slow, not dead — the
            // lower tiers may still answer quickly.
            let countsTowardDead: Bool = {
                if case LXError.javascript = error { return true }
                return false
            }()
            let timedOut: Bool = {
                if case LXError.requestTimedOut = error { return true }
                return false
            }()
            return outcome(kind: .failed, failure: error.localizedDescription,
                           countsTowardDead: countsTowardDead, timedOut: timedOut)
        }
    }

    private enum SlotAskError: Error {
        case invalidURL
        case previewExcluded
        case previewResponse
        /// The returned URL's head probe proved the link dead
        /// (HTTP error / connection failure / non-audio body):
        /// AVPlayer would fail on it too, so the slot fails
        /// here and the URL joins this resolve's exclusions
        /// instead of winning on its label.
        case deadURL(URL)

        var attemptText: String {
            switch self {
            case .invalidURL: return "无效URL"
            case .previewExcluded: return "试听地址已排除"
            case .previewResponse: return "试听片段"
            case .deadURL: return "地址不可达"
            }
        }

        var detailText: String {
            switch self {
            case .invalidURL: return "返回无效URL"
            case .previewExcluded: return "试听地址已排除"
            case .previewResponse: return "返回试听片段"
            case .deadURL: return "返回的播放地址无法访问"
            }
        }

        var failureText: String {
            switch self {
            case .invalidURL: return "返回了无效的播放地址"
            case .previewExcluded: return "只返回试听地址"
            case .previewResponse: return "只返回试听片段"
            case .deadURL: return "音源返回的地址无法访问"
            }
        }
    }

    /// Performs a real, read-only musicUrl request against the selected LX
    /// source. The test metadata is bundled locally so health checks never
    /// call a built-in music-platform catalogue endpoint.
    func checkSelectedSource() async -> SourceCheckResult {
        ensureSelectedSourceLoaded()
        // At launch this waits for the deferred engine creation
        // (post-splash) instead of evaluating the script during
        // startup; a user-triggered check after launch finds
        // the engine already created and proceeds at once.
        if let loadedID, let engine = engines[loadedID] {
            await awaitCreation(of: engine)
        }
        await waitForSourceReady()
        guard LXSourceStore.shared.selectedSource != nil else {
            return SourceCheckResult(status: .unavailable,
                                     message: "未选择音源",
                                     detail: "请先导入并启用一个 LX User API 音源。")
        }
        guard let engine = loadedID.flatMap({ engines[$0] }), engine.context != nil else {
            return SourceCheckResult(status: .unavailable,
                                     message: "音源脚本加载失败",
                                     detail: statusMessage)
        }

        let platformOrder = ["wy", "tx"]
        let supportedPlatforms = platformOrder.filter {
            engine.capabilities[$0]?.contains("musicUrl") == true
        }
        guard !supportedPlatforms.isEmpty else {
            let detail = engine.capabilities.isEmpty
                ? "脚本没有返回平台能力。"
                : "脚本已加载，但没有提供 musicUrl 接口。"
            return SourceCheckResult(status: .unavailable,
                                     message: "没有可用的播放接口",
                                     detail: detail)
        }

        var failures: [String] = []
        for platform in supportedPlatforms {
            let platformName = LXCatalogPlatform.displayName(for: platform)
            let track: Track
            if let current = PlayerService.shared.currentTrack, current.source == platform {
                track = current
            } else {
                let catalogPlatform = LXCatalogPlatform(rawValue: platform)
                let result: [Track]?
                if let catalogPlatform {
                    result = try? await LXCatalogService.search("周杰伦 晴天", platform: catalogPlatform,
                                                               page: 1, limit: 1)
                } else {
                    result = nil
                }
                track = result?.first ?? sourceCheckTrack(for: platform)
            }

            let supportedQualitys = supportedQualityNames(for: track, platform: platform,
                                                           qualityCapabilities: engine.qualityCapabilities)
            let info = musicInfo(for: track, platform: platform, qualities: supportedQualitys,
                                 qualityCapabilities: engine.qualityCapabilities)
            // Probe from the top: the test reports the best tier the source really serves, not the one
            // picked in settings (which only ever asked for a single tier).
            let ladder = (supportedQualitys.isEmpty
                          ? ["jymaster", "atmos", "dolby", "flac24bit", "flac", "320k", "128k"]
                          : supportedQualitys)
                .map(Self.normalizedQuality)
                .filter { Self.qualityRank($0) >= 0 }
            var tiers: [String] = []
            for tier in ladder where !tiers.contains(tier) { tiers.append(tier) }
            tiers.sort { Self.qualityRank($0) > Self.qualityRank($1) }
            var best: String?
            for tier in tiers.prefix(8) {
                guard let response = try? await request(engine: engine, source: platform, action: "musicUrl",
                                                        info: ["type": protocolQualityToken(tier, platform: platform, qualityCapabilities: engine.qualityCapabilities), "musicInfo": info],
                                                        timeout: Self.raceRequestTimeout),
                      let (_, data) = Self.audioURLAndData(from: response),
                      !(data.map { Self.isPreviewResponse($0, expectedDuration: track.duration) } ?? false) else { continue }
                let actual = data.map { Self.resolvedQuality(data: $0, requested: tier,
                                                  available: supportedQualitys.isEmpty ? [tier] : supportedQualitys) } ?? "unknown"
                best = actual == "unknown" ? tier : actual
                break
            }
            if let best {
                let detail = "已通过 \(platformName) 的 musicUrl 接口，实测最高可取到：\(best)"
                let result = SourceCheckResult(status: .available, message: "音源可用", detail: detail)
                statusMessage = "\(result.message)：\(detail)"
                return result
            }
            failures.append("\(platformName)：没有返回有效播放地址")
        }

        let detail = failures.isEmpty ? "音源没有返回可播放地址。" : failures.joined(separator: "；")
        let result = SourceCheckResult(status: .unavailable,
                                       message: "音源不可用",
                                       detail: detail)
        statusMessage = "\(result.message)：\(detail)"
        return result
    }

    /// The quality tokens `sourceID`'s script declares per
    /// platform, after ensuring its engine is loaded. Returns
    /// an empty dictionary (and logs why) when the source is
    /// missing or its script fails to initialise.
    func capabilities(forSourceID id: String) async -> [String: [String]] {
        guard let source = LXSourceStore.shared.sources.first(where: { $0.id == id }) else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "LX 音源",
                message: "读取音源能力失败：音源不存在",
                detail: "sourceID：\(id)")
            return [:]
        }
        let engine = ensureEngine(for: source)
        let ready = await activate(engine, waitTime: 6)
        if ready, !engine.initSettled {
            // Seeded capabilities answered early; wait briefly
            // for the live `init` so the UI shows this launch's
            // declaration, not last launch's seed.
            await waitForEngineReady(engine, maxWait: 3)
        }
        guard engine.initFailedMessage == nil, !engine.qualityCapabilities.isEmpty else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "LX 音源",
                message: "读取音源能力失败：「\(source.name)」",
                detail: engine.initFailedMessage ?? "脚本没有返回平台能力")
            return [:]
        }
        return engine.qualityCapabilities.filter { !$0.value.isEmpty }
    }

    /// Measures one source's real parse latency: issues a
    /// genuine musicUrl request (the current track when the
    /// source serves its platform, otherwise the connectivity
    /// test track) and returns the milliseconds until a usable
    /// direct link came back. Failures throw `LXError` with a
    /// readable reason (script error text, timeout, or no
    /// usable link).
    func measureLatency(sourceID id: String) async throws -> Int {
        guard let source = LXSourceStore.shared.sources.first(where: { $0.id == id }) else {
            throw LXError.sourceUnavailable("音源不存在")
        }
        let engine = ensureEngine(for: source)
        guard await activate(engine, waitTime: 6) else {
            throw LXError.sourceUnavailable(engine.initFailedMessage ?? "音源脚本未就绪")
        }
        let platformOrder = ["wy", "tx"]
        let supportedPlatforms = platformOrder.filter {
            engine.capabilities[$0]?.contains("musicUrl") == true
        }
        guard !supportedPlatforms.isEmpty else {
            throw LXError.sourceUnavailable("脚本没有提供 musicUrl 接口")
        }
        let current = PlayerService.shared.currentTrack
        let platform = supportedPlatforms.first(where: { $0 == current?.source }) ?? supportedPlatforms[0]
        let track: Track
        if let current, current.source == platform {
            track = current
        } else if let catalogPlatform = LXCatalogPlatform(rawValue: platform),
                  let found = try? await LXCatalogService.search("周杰伦 晴天", platform: catalogPlatform,
                                                                 page: 1, limit: 1),
                  let first = found.first {
            track = first
        } else {
            track = sourceCheckTrack(for: platform)
        }
        let declared = engine.qualityCapabilities[platform, default: []]
            .map { Self.normalizedQuality($0) }
            .filter { Self.qualityOrder.contains($0) }
        // A mid tier reflects a realistic ask without paying a
        // top-tier backend chain; fall back to the lowest
        // declared tier when 320k is not offered.
        let tier = declared.contains("320k") ? "320k"
            : (declared.min(by: { Self.qualityRank($0) < Self.qualityRank($1) }) ?? "128k")
        let startedAt = Date()
        do {
            let response = try await request(
                engine: engine, source: platform, action: "musicUrl",
                info: ["type": protocolQualityToken(tier, platform: platform, qualityCapabilities: engine.qualityCapabilities),
                       "musicInfo": musicInfo(for: track, platform: platform,
                                              qualities: declared.isEmpty ? [tier] : declared,
                                              qualityCapabilities: engine.qualityCapabilities)],
                timeout: Self.slotRetryTimeout)
            let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            guard let (_, data) = Self.audioURLAndData(from: response),
                  !(data.map { Self.isPreviewResponse($0, expectedDuration: track.duration) } ?? false) else {
                throw LXError.sourceUnavailable("音源没有返回可用的播放地址")
            }
            recordSlotResult(sourceID: id, success: true, durationMs: elapsedMs)
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 音源",
                message: "音源「\(source.name)」解析延迟 \(elapsedMs)ms",
                detail: "平台：\(platform)　请求档：\(tier)　曲目：《\(track.name)》")
            return elapsedMs
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LXError {
            recordSlotResult(sourceID: id, success: false,
                             durationMs: Int(Date().timeIntervalSince(startedAt) * 1000))
            DiagnosticLogStore.shared.append(
                level: .warning, category: "LX 音源",
                message: "音源「\(source.name)」延迟测试失败",
                detail: error.localizedDescription)
            throw error
        } catch {
            recordSlotResult(sourceID: id, success: false,
                             durationMs: Int(Date().timeIntervalSince(startedAt) * 1000))
            throw LXError.javascript(error.localizedDescription)
        }
    }

    func resolveLyrics(for track: Track) async throws -> ResolvedLyrics {
        try await resolveLyricsAcrossSources(for: track)
    }
    private func resolveLyricsAcrossSources(for track: Track) async throws -> ResolvedLyrics {
        let playbackSources = LXSourceStore.shared.playbackSources
        guard !playbackSources.isEmpty else { throw LXError.noSource }

        let primaryPlatform = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        for source in playbackSources {
            let engine = ensureEngine(for: source)
            guard await activate(engine) else { continue }
            for platform in sourceCandidates(capabilities: engine.capabilities, for: track, action: "lyric") {
                let requestTrack: Track
                if platform == primaryPlatform {
                    requestTrack = track
                } else {
                    guard let matched = await matchedTracks(for: track, platforms: [platform])[platform] else { continue }
                    requestTrack = matched
                }

                for attempt in 0..<2 {
                    guard let response = try? await request(
                        engine: engine,
                        source: platform,
                        action: "lyric",
                        info: [
                            "type": "lyric",
                            "musicInfo": musicInfo(for: requestTrack, platform: platform,
                                                   qualityCapabilities: engine.qualityCapabilities)
                        ],
                        timeout: Self.raceRequestTimeout
                    ), let lyrics = await lyricPayload(from: response) else {
                        if attempt == 0 { try? await Task.sleep(for: .milliseconds(350)) }
                        continue
                    }
                    return lyrics
                }
            }
        }
        throw LXError.resolveFailed([])
    }

    /// LX source scripts do not all return the same lyric shape. In the wild
    /// `data` may be a string, an object with `lyric`/`lrc`, or an object that
    /// points to a separate LRC URL. Accept all of those forms so QQ
    /// and other sources are not incorrectly reported as lyric-less.
    private func lyricPayload(from response: [String: Any]) async -> ResolvedLyrics? {
        let raw = response["data"]
        let object = raw as? [String: Any]
        var lyric = raw as? String
        var tlyric: String?
        var rlyric: String?
        var lxlyric: String?
        var yrc: String?

        if let object {
            func text(_ keys: [String]) -> String? {
                for key in keys {
                    if let value = object[key] as? String,
                       !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
                    if let nested = object[key] as? [String: Any],
                       let value = nested["lyric"] as? String { return value }
                }
                return nil
            }
            lyric = text(["lyric", "lrc", "lyricText", "content", "text"])
            tlyric = text(["tlyric", "translation", "translatedLyric"])
            rlyric = text(["rlyric", "romalrc", "romaji"])
            lxlyric = text(["lxlyric"])
            yrc = text(["yrc", "verbatim", "wordLyric"])

            if lyric == nil,
               let urlString = text(["lrcUrl", "lyricUrl", "url"]),
               let url = URL(string: urlString),
               let (data, response) = try? await URLSession.shared.data(from: url),
               (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true {
                lyric = String(data: data, encoding: .utf8)
            }
        }

        guard let lyric = lyric ?? yrc,
              !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ResolvedLyrics(lyric: lyric, tlyric: tlyric, rlyric: rlyric,
                              lxlyric: lxlyric, yrc: yrc)
    }

    enum LXError: LocalizedError {
        case noSource
        case resolveFailed([String])
        case sourceUnavailable(String)
        case requestTimedOut
        case javascript(String)

        var errorDescription: String? {
            switch self {
            case .noSource: return "请先在“设置 → LX 音源”中导入并启用音源"
            case .resolveFailed(let failures):
                guard !failures.isEmpty else { return "LX 音源没有返回可播放地址" }
                return "LX 解析失败：" + failures.prefix(3).joined(separator: "；")
            case .sourceUnavailable(let status):
                return status.isEmpty ? "LX 音源尚未返回可用播放接口" : status
            case .javascript(let message): return message
            case .requestTimedOut: return "LX 音源请求超时，请检查音源服务器和网络后重试"
            }
        }
    }

    private func installHostFunctions(in js: JSContext, engine: SourceEngine) {
        let consoleLog: @convention(block) (String) -> Void = { message in
            print("[LX] \(message)")
        }
        let console = JSValue(newObjectIn: js)
        console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
        console?.setObject(consoleLog, forKeyedSubscript: "info" as NSString)
        console?.setObject(consoleLog, forKeyedSubscript: "warn" as NSString)
        console?.setObject(consoleLog, forKeyedSubscript: "error" as NSString)
        js.setObject(console, forKeyedSubscript: "console" as NSString)

        let nativeCall: @convention(block) (String, String, String) -> Void = { [weak self, weak engine] key, action, data in
            Task { @MainActor in
                guard let self, let engine, engine.key == key else { return }
                self.handleNativeCall(engine: engine, action: action, data: data)
            }
        }
        js.setObject(nativeCall, forKeyedSubscript: "__lx_native_call__" as NSString)

        let str2b64: @convention(block) (String) -> String = { Data($0.utf8).base64EncodedString() }
        let b642buf: @convention(block) (String) -> String = { value in
            let bytes = Data(base64Encoded: value) ?? Data()
            return "[" + bytes.map(String.init).joined(separator: ",") + "]"
        }
        let md5: @convention(block) (String) -> String = { value in
            md5Hex(value.removingPercentEncoding ?? value)
        }
        let aes: @convention(block) (String, String, String, String) -> String = { input, key, iv, mode in
            aesEncrypt(input: input, key: key, iv: iv, mode: mode)
        }
        let rsa: @convention(block) (String, String, String) -> String = { input, publicKey, padding in
            rsaEncrypt(input: input, publicKey: publicKey, padding: padding)
        }
        js.setObject(str2b64, forKeyedSubscript: "__lx_native_call__utils_str2b64" as NSString)
        js.setObject(b642buf, forKeyedSubscript: "__lx_native_call__utils_b642buf" as NSString)
        js.setObject(md5, forKeyedSubscript: "__lx_native_call__utils_str2md5" as NSString)
        js.setObject(aes, forKeyedSubscript: "__lx_native_call__utils_aes_encrypt" as NSString)
        js.setObject(rsa, forKeyedSubscript: "__lx_native_call__utils_rsa_encrypt" as NSString)

        let timeout: @convention(block) (Int, Int) -> Void = { [weak self, weak engine] id, delay in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(0, delay))) {
                Task { @MainActor in
                    guard let self, let engine else { return }
                    self.callJS(engine: engine, action: "__set_timeout__", data: id)
                }
            }
        }
        js.setObject(timeout, forKeyedSubscript: "__lx_native_call__set_timeout" as NSString)
    }

    private func handleNativeCall(engine: SourceEngine, action: String, data: String) {
        guard let payloadData = data.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: payloadData) else { return }
        if action == "cancelRequest", let requestKey = object as? String {
            engine.tasks.removeValue(forKey: requestKey)?.cancel()
            engine.taskOwners.removeValue(forKey: requestKey)
            return
        }
        guard let payload = object as? [String: Any] else { return }
        switch action {
        case "updateAlert", "showUpdateAlert":
            recordUpdateNotice(engine: engine, payload: payload)
        case "init":
            engine.fallbackTask?.cancel()
            engine.fallbackTask = nil
            engine.initSettled = true
            engine.initElapsedMs = Date().timeIntervalSince(engine.initStartedAt) * 1000
            guard payload["status"] as? Bool != false else {
                engine.initFailedMessage = (payload["errorMessage"] as? String).map { "LX 音源初始化失败：\($0)" }
                    ?? "LX 音源初始化失败"
                if loadedID == engine.sourceID { statusMessage = engine.initFailedMessage ?? statusMessage }
                return
            }
            engine.initFailedMessage = nil
            if let info = payload["info"] as? [String: Any],
               let alert = info["updateAlert"] as? [String: Any] {
                recordUpdateNotice(engine: engine, payload: alert)
            }
            if let info = payload["info"] as? [String: Any],
               let sources = info["sources"] as? [String: Any] {
                // Script-declared platforms the app cannot serve
                // are dropped here, so no later stage can send
                // them a request or present them as usable.
                engine.capabilities = sources.reduce(into: [:]) { result, pair in
                    guard isSupportedScriptPlatform(pair.key),
                          let value = pair.value as? [String: Any] else { return }
                    let actions = value["actions"] as? [String] ?? []
                    result[pair.key] = actions
                }
                engine.qualityCapabilities = sources.reduce(into: [:]) { result, pair in
                    guard isSupportedScriptPlatform(pair.key),
                          let value = pair.value as? [String: Any] else { return }
                    result[pair.key] = value["qualitys"] as? [String] ?? []
                }
                engine.capabilitiesFromCache = false
                persistCapabilities(of: engine)
                if loadedID == engine.sourceID {
                    mirrorPrimaryEngine(engine)
                }
            }
        case "request":
            if let requestKey = payload["requestKey"] as? String,
               let url = payload["url"] as? String,
               let requestURL = URL(string: url) {
                sendScriptRequest(engine: engine, requestKey: requestKey, url: requestURL,
                                  options: payload["options"] as? [String: Any] ?? [:])
            }
        case "cancelRequest":
            break
        case "response":
            guard let requestKey = payload["requestKey"] as? String else { return }
            if payload["status"] as? Bool == true, let result = payload["result"] as? [String: Any] {
                engine.pending.removeValue(forKey: requestKey)?.resume(returning: result)
            } else {
                let message = (payload["errorMessage"] as? String)
                    ?? (payload["message"] as? String)
                    ?? (payload["msg"] as? String)
                    ?? "LX 音源没有返回有效响应"
                engine.pending.removeValue(forKey: requestKey)?.resume(throwing: LXError.javascript(message))
            }
        default: break
        }
    }

    /// Records a script's `updateAlert` for the settings UI.
    /// Accepts the protocol's `{log, updateUrl}` shape and the
    /// common aliases older bridges forward.
    private func recordUpdateNotice(engine: SourceEngine, payload: [String: Any]) {
        let log = (payload["log"] as? String)
            ?? (payload["message"] as? String)
            ?? (payload["updateLog"] as? String)
            ?? ""
        let urlText = (payload["updateUrl"] as? String)
            ?? (payload["url"] as? String)
            ?? (payload["link"] as? String)
        let url = urlText.flatMap { URL(string: $0) }
            .flatMap { ($0.scheme == "http" || $0.scheme == "https") ? $0 : nil }
        guard !log.isEmpty || url != nil else { return }
        sourceUpdateNotices[engine.sourceID] = LXSourceUpdateNotice(log: log, url: url)
        DiagnosticLogStore.shared.append(
            level: .info, category: "LX 音源",
            message: "音源「\(engine.sourceName)」提示有更新",
            detail: log.isEmpty ? (url?.absoluteString ?? "") : log)
    }

    private func sendScriptRequest(engine: SourceEngine, requestKey: String, url: URL, options: [String: Any]) {
        var request = URLRequest(url: url)
        request.httpMethod = (options["method"] as? String ?? "GET").uppercased()
        // Match LX Mobile's request helper. A number of source backends reject
        // URLSession's default identity or return HTML without these headers.
        request.setValue("Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let headers = options["headers"] as? [String: Any] {
            headers.forEach { request.setValue(String(describing: $0.value), forHTTPHeaderField: $0.key) }
        }
        let method = request.httpMethod ?? "GET"
        if let body = options["body"], !(body is NSNull) {
            if let string = body as? String {
                request.httpBody = Data(string.utf8)
            } else if JSONSerialization.isValidJSONObject(body) {
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            }
            if request.value(forHTTPHeaderField: "Content-Type") == nil,
               method == "POST" || method == "PUT" || method == "PATCH" {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        } else if let form = options["form"] as? [String: Any] {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(form.map { "\($0.key.lxFormEncoded)=\(String(describing: $0.value).lxFormEncoded)" }.joined(separator: "&").utf8)
        } else if let formData = options["formData"] as? String {
            // Some older LX sources pass an already encoded formData string.
            // Preserve it instead of silently dropping the POST body.
            request.httpBody = Data(formData.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        if let timeout = options["timeout"] as? Double, timeout > 0 { request.timeoutInterval = min(timeout / 1000, 60) }
        let wantsBinary = options["binary"] as? Bool == true

        let task = session.dataTask(with: request) { [weak self, weak engine] data, response, error in
            Task { @MainActor in
                guard let self, let engine else { return }
                engine.tasks.removeValue(forKey: requestKey)
                engine.taskOwners.removeValue(forKey: requestKey)
                let rawBody = data ?? Data()
                let body: Any
                if wantsBinary {
                    // Binary responses are not parsed. The current LX source
                    // bridge only uses textual/JSON responses, but preserving
                    // this branch keeps the User API contract intact.
                    body = String(data: rawBody, encoding: .utf8) ?? ""
                } else if let jsonBody = try? JSONSerialization.jsonObject(with: rawBody) {
                    // LX User API scripts expect response.body to behave like
                    // LX Mobile's request helper: JSON bodies are objects,
                    // while non-JSON bodies remain strings.
                    body = jsonBody
                } else {
                    body = String(data: rawBody, encoding: .utf8) ?? ""
                }
                let http = response as? HTTPURLResponse
                var result: [String: Any] = [
                    "requestKey": requestKey,
                    "response": ["statusCode": http?.statusCode ?? 0,
                                  "statusMessage": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 0),
                                  "headers": (http?.allHeaderFields ?? [:]).reduce(into: [:]) { $0[String(describing: $1.key)] = String(describing: $1.value) },
                                  "body": body,
                                  "url": http?.url?.absoluteString ?? url.absoluteString,
                                  "ok": (200..<300).contains(http?.statusCode ?? 0)],
                ]
                if let error { result["error"] = error.localizedDescription }
                self.callJS(engine: engine, action: "response", data: result)
            }
        }
        engine.tasks[requestKey] = task
        engine.taskOwners[requestKey] = engine.activeCallKeys
        task.resume()
    }

    /// Cancels the script HTTP tasks that only the given
    /// musicUrl call owns (a race loser or a timed-out request).
    /// Tasks issued while several calls were active are left
    /// alone: their responses are dropped by the pending map
    /// instead of risking a sibling call's request.
    private func cancelOwnedTasks(engine: SourceEngine, callKey: String) {
        for (scriptKey, owners) in engine.taskOwners where owners == [callKey] {
            engine.tasks.removeValue(forKey: scriptKey)?.cancel()
            engine.taskOwners.removeValue(forKey: scriptKey)
        }
    }

    private func request(engine: SourceEngine, source: String, action: String, info: [String: Any],
                         timeout: TimeInterval = 7) async throws -> [String: Any] {
        guard engine.context != nil else { throw LXError.noSource }
        // A settled init failure answers at once with its real
        // reason instead of burning the full slot timeout on a
        // script that never registered its request handler.
        if engine.initSettled, let failure = engine.initFailedMessage {
            throw LXError.javascript(failure)
        }
        guard !Task.isCancelled else { throw CancellationError() }
        let requestKey = "request__\(UUID().uuidString)"
        engine.activeCallKeys.insert(requestKey)
        defer { engine.activeCallKeys.remove(requestKey) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                engine.pending[requestKey] = continuation
                if !callJS(engine: engine, action: "request", data: ["requestKey": requestKey,
                                                                  "data": ["source": source, "action": action, "info": info]]) {
                    engine.pending.removeValue(forKey: requestKey)?
                        .resume(throwing: LXError.javascript("LX 桥接未就绪，音源请求未能发出"))
                    return
                }
                Task { @MainActor [weak self, weak engine] in
                    let nanoseconds = UInt64(max(0.25, timeout) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: nanoseconds)
                    guard let self, let engine,
                          let pendingRequest = engine.pending.removeValue(forKey: requestKey) else { return }
                    self.cancelOwnedTasks(engine: engine, callKey: requestKey)
                    pendingRequest.resume(throwing: LXError.requestTimedOut)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self, weak engine] in
                guard let self, let engine,
                      let pendingRequest = engine.pending.removeValue(forKey: requestKey) else { return }
                self.cancelOwnedTasks(engine: engine, callKey: requestKey)
                pendingRequest.resume(throwing: CancellationError())
            }
        }
    }

    /// `init` is delivered through a main-actor callback. A number of user API
    /// sources initialise through a short network request, so do not reject
    /// the first playback request before that response has had a chance to
    /// arrive.  We still stop after a bounded interval and report the source
    /// state instead of inventing capabilities.
    private func waitForSourceReady(maxWait: TimeInterval = 6) async {
        guard let loadedID, let engine = engines[loadedID] else { return }
        await waitForEngineReady(engine, maxWait: maxWait)
    }

    private func waitForEngineReady(_ engine: SourceEngine, maxWait: TimeInterval) async {
        // A deferred creation is not a failure: wait for it
        // (without forcing it earlier) before judging readiness.
        if engine.creationPending {
            await awaitCreation(of: engine)
        }
        guard engine.context != nil else { return }
        let attempts = max(1, Int(ceil(maxWait / 0.05)))
        for _ in 0..<attempts {
            guard !Task.isCancelled else { return }
            if engine.initSettled || engine.context == nil { return }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
        }
    }

    /// Never leave an engine in a permanent loading state.  Crucially this
    /// timeout must not manufacture a platform/quality capability table: that
    /// made unsupported routes appear selectable and broke genuine playback.
    private func scheduleInitializationFallback(for engine: SourceEngine) {
        engine.fallbackTask = Task { @MainActor [weak self, weak engine] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self, let engine,
                  !engine.initSettled,
                  self.engines[engine.sourceID] === engine else { return }
            engine.initSettled = true
            engine.initFailedMessage = "音源未在 6 秒内返回平台能力，请重新加载或更换音源"
            if self.loadedID == engine.sourceID {
                self.statusMessage = engine.initFailedMessage ?? self.statusMessage
            }
        }
    }

    @discardableResult
    private func callJS(engine: SourceEngine, action: String, data: Any? = nil) -> Bool {
        guard let context = engine.context, let function = context.objectForKeyedSubscript("__lx_native__") else { return false }
        let encoded: String?
        // JSONSerialization throws an Objective-C exception (not a Swift
        // Error) for a scalar passed without fragment support.  LX scripts
        // legitimately call the bridge with scalar values for timers and
        // cancellation, so validate the value before serializing it.  A bad
        // provider payload is ignored instead of taking down the app.
        if let data {
            let isFragment = data is String
                || data is NSNumber
                || data is Int
                || data is Int8
                || data is Int16
                || data is Int32
                || data is Int64
                || data is UInt
                || data is UInt8
                || data is UInt16
                || data is UInt32
                || data is UInt64
                || data is Double
                || data is Float
                || data is Bool
                || data is NSNull
            let isContainerValue = data is [Any]
                || data is [String: Any]
                || data is NSArray
                || data is NSDictionary
            let isContainer = isContainerValue && JSONSerialization.isValidJSONObject(data)
            let options: JSONSerialization.WritingOptions = isContainer ? [] : [.fragmentsAllowed]
            if isContainer || isFragment,
               let json = try? JSONSerialization.data(withJSONObject: data, options: options),
               let string = String(data: json, encoding: .utf8) {
                encoded = string
            } else {
                encoded = nil
                print("[LX] ignored non-JSON bridge payload for action \(action)")
            }
        } else {
            encoded = nil
        }
        if let encoded {
            _ = function.call(withArguments: [engine.key, action, encoded])
        } else {
            _ = function.call(withArguments: [engine.key, action])
        }
        return true
    }

    private func sourceCandidates(capabilities: [String: [String]], for track: Track, action: String = "musicUrl") -> [String] {
        let primary = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        var values: [String] = []

        // Only wy/tx are built-in catalogue platforms. A track
        // whose own platform is unsupported (for example an
        // imported playlist format) is never sent to an LX source
        // as its own platform; it is matched against the
        // supported catalogue platforms instead.
        if Self.supportedScriptPlatforms.contains(primary) {
            values.append(primary)
            // Scripts are asked across the searchable platforms
            // (the same recording matched per platform), as in
            // the CodaChain race; there is no single-platform
            // switch.
            values.append(contentsOf: ["wy", "tx"])
        } else {
            values.append(contentsOf: ["wy", "tx"])
        }
        var seen = Set<String>()
        return values.filter { platform in
            capabilities[platform]?.contains(action) == true && seen.insert(platform).inserted
        }
    }

    /// Waits until the engine can serve requests. An engine whose
    /// capabilities were seeded from the persisted cache is ready
    /// immediately; the live `init` still refreshes them in the
    /// background.
    ///
    /// Foreground callers (playback, downloads, lyrics) pass the
    /// default `forceCreation: true`: a still-deferred engine is
    /// created on the spot, exactly as it was before creation
    /// became deferrable. Launch warm-up passes `false` and
    /// waits for the deferred creation instead.
    private func activate(_ engine: SourceEngine,
                          waitTime: TimeInterval = 6,
                          forceCreation: Bool = true) async -> Bool {
        guard !Task.isCancelled else { return false }
        engine.lastUsedAt = Date()
        if engine.creationPending {
            if forceCreation {
                engine.deferredCreationTask?.cancel()
                performContextCreation(for: engine)
            } else {
                await awaitCreation(of: engine)
            }
        }
        if engine.isReady { return true }
        await waitForEngineReady(engine, maxWait: waitTime)
        return !Task.isCancelled && engine.isReady
    }

    private func canonicalPlatform(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else { return nil }
        switch value {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            return "wy"
        case "tx", "qq", "qqmusic", "qq-music": return "tx"
        case "kg", "kugou": return "kg"
        case "kw", "kuwo": return "kw"
        case "am", "apple", "applemusic", "apple-music": return "am"
        case "dz", "deezer": return "dz"
        // Legacy strings (build132): stored am/dz/ytm
        // tracks keep canonicalizing so the LX race and
        // cross-platform fallback recognize them.
        case "ytm", "youtube", "youtube-music", "youtubemusic": return "ytm"
        default: return value
        }
    }

    /// Catalogue platforms this app can actually serve. A user
    /// script may declare additional platforms; those entries
    /// are ignored (never sent a request, never presented as
    /// usable) instead of failing the script's init.
    private static let supportedScriptPlatforms: Set<String> = ["wy", "tx", "kg", "kw"]

    private func isSupportedScriptPlatform(_ key: String) -> Bool {
        guard let canonical = canonicalPlatform(key) else { return false }
        return Self.supportedScriptPlatforms.contains(canonical)
    }

    /// This is only request metadata for the source's health check. It is not
    /// a playback catalogue and it never leaves the device except as part of
    /// the user-selected source's own `musicUrl` request.
    private func sourceCheckTrack(for platform: String) -> Track {
        Track(
            id: 186_016,
            name: "晴天",
            artists: [ArtistRef(id: 1, name: "周杰伦")],
            album: AlbumRef(id: 0, name: "音源连通性测试", picUrl: nil),
            durationMS: 269_000,
            source: platform,
            sourceMetadata: [
                "id": "186016",
                "songmid": "186016",
                "songId": "186016",
                "copyrightId": "186016",
            ]
        )
    }

    // Canonical LX quality tokens, ordered from lowest to highest. Source-specific
    // names are normalized into this list only when the imported source declares them.
    private static let qualityOrder = ["128k", "320k", "flac", "flac24bit", "surround", "dolby", "atmos", "jymaster"]

    func availableQualityNames(for track: Track) async -> [String] {
        // Do not serially wake every imported source when the picker opens.
        // The first three are the same priority order used for playback; a
        // later dead source can still be tested from source management.
        // Only the primary source: probing backups meant reloading their scripts every time the picker opened.
        let playbackSources = Array(LXSourceStore.shared.playbackSources.prefix(1))
        let primaryPlatform = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        var available = Set<String>()
        if let songTiers = await PlatformQualityInfo.shared.tiers(for: track) {
            // The platform's own file table is exact: no per-song probing needed.
            return Self.qualityOrder.reversed().filter(songTiers.contains)
        }
        if SettingsManager.shared.playbackSourceMode != .thirdParty {
            if primaryPlatform == "wy", MeloXNeteaseDirectClient.shared.isLoggedIn {
                await AccountStore.shared.ensureVIPInfo()
                available.formUnion(await NeteaseAPI.officialQualityNames(
                    for: track.id,
                    duration: track.duration,
                    allowPremium: AccountStore.shared.hasActiveVIP,
                    availability: track.audioAvailability
                ))
            } else if primaryPlatform == "tx", QQMusicSessionStore.shared.isLoggedIn {
                available.formUnion(await officialQualityNames(for: track, platform: "tx"))
            }
        }
        for source in playbackSources {
            guard !Task.isCancelled else { break }
            // The picker should not wait for the full playback/source startup
            // budget. Playback keeps the longer default; quality discovery can
            // retry when the source has finished initializing. A
            // resident engine with cached capabilities is ready at
            // once.
            let engine = ensureEngine(for: source)
            guard await activate(engine, waitTime: Self.qualityProbeTimeout) else { continue }
            let platforms = sourceCandidates(capabilities: engine.capabilities, for: track, action: "musicUrl")
            // Quality probing is per-song and performs real network requests.
            // Probe the track's own catalogue first; only use one fallback
            // catalogue when that source cannot serve the primary platform.
            // This keeps the picker accurate without turning it into dozens of
            // cross-platform requests every time the sheet opens.
            let platformsToProbe = platforms.contains(primaryPlatform)
                ? [primaryPlatform]
                : Array(platforms.prefix(1))
            for platform in platformsToProbe {
                guard !Task.isCancelled else { break }
                let qualityTrack: Track
                if platform == primaryPlatform {
                    qualityTrack = track
                } else {
                    guard let matched = await matchedTracks(for: track, platforms: [platform])[platform] else { continue }
                    qualityTrack = matched
                }
                let declaredQualities = supportedQualityNames(for: qualityTrack, platform: platform,
                                                               qualityCapabilities: engine.qualityCapabilities)
                // `qualitys` describes what the adapter claims to support,
                // not what this particular song actually has.  Probe the
                // song's musicUrl response before exposing a quality picker;
                // otherwise a source that declares lossless/master globally
                // makes a 128K-only track advertise unavailable tiers.
                available.formUnion(await probeQualityNames(
                    engine: engine,
                    platform: platform,
                    track: qualityTrack,
                    declared: declaredQualities
                ))
            }
        }
        let order = Self.qualityOrder
        // The UI is best-first; protocol requests still use the canonical order.
        return order.reversed().filter(available.contains)
    }

    /// Probe account endpoints instead of presenting a hard-coded capability
    /// list. A returned URL and returned provider quality are both required,
    /// so a VIP-only or unavailable tier never appears in the picker.
    private func officialQualityNames(for track: Track, platform: String) async -> [String] {
        var result: [String] = []

        func append(_ resolvedQuality: String) {
            guard let quality = AudioQuality(lxType: resolvedQuality),
                  !result.contains(quality.lxType) else { return }
            result.append(quality.lxType)
        }

        if platform == "tx", let cookie = QQMusicSessionStore.shared.cookie {
            let songMid = track.sourceMetadata["songmid"] ?? String(track.id)
            let mediaMid = track.sourceMetadata["strMediaMid"]?.isEmpty == false
                ? track.sourceMetadata["strMediaMid"]
                : track.sourceMetadata["media_mid"]
            for requested in ["jymaster", "flac24bit", "atmos", "dolby", "flac", "320k", "128k"] {
                if let audio = try? await QQMusicAPI.shared.musicURL(
                    songMid: songMid, mediaMid: mediaMid, quality: requested, cookie: cookie
                ), isValidAudioURL(audio.url) {
                    append(audio.quality)
                }
            }
        }

        return result
    }

    private func probeQualityName(
        engine: SourceEngine,
        platform: String,
        track: Track,
        requested: String,
        requestedQualities: [String]
    ) async -> String? {
        let cacheKey = "\(track.playbackKey)|\(platform)|\(Self.normalizedQuality(requested))"
        if let hit = qualityProbeCache[cacheKey], Date().timeIntervalSince(hit.at) < 600 { return hit.value }
        do {
            let response = try await request(
                engine: engine,
                source: platform,
                action: "musicUrl",
                info: [
                    "type": protocolQualityToken(requested, platform: platform, qualityCapabilities: engine.qualityCapabilities),
                    "musicInfo": musicInfo(
                        for: track,
                        platform: platform,
                        qualities: requestedQualities,
                        qualityCapabilities: engine.qualityCapabilities
                    )
                ],
                timeout: Self.qualityProbeTimeout
            )
            guard let (url, data) = Self.audioURLAndData(from: response) else {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音质探测",
                    message: "\(track.name) · 请求 \(requested) 失败",
                    detail: "音源：\(engine.sourceName)　平台：\(platform)　原因：返回无效URL"
                )
                return nil
            }

            // The file itself is the evidence: read its header (FLAC sample rate / bit depth) or work out
            // the real bitrate from its size. Only when the file cannot be inspected does the source's
            // own label count.
            let label = data.map { Self.resolvedQuality(
                data: $0,
                requested: requested,
                available: requestedQualities
            ) } ?? "unknown"
            let measureResult = await RemoteAudioInspector.measure(of: url, duration: track.duration)
            let measured: String?
            let measureNote: String
            switch measureResult {
            case .tier(let tier): measured = tier; measureNote = tier
            case .unreachable: measured = nil; measureNote = "地址不可达"
            case .inconclusive: measured = nil; measureNote = "无法读取"
            }
            DiagnosticLogStore.shared.append(
                level: .info, category: "音质探测",
                message: "\(track.name) · 请求 \(requested)",
                detail: "音源标签：\(label)\n文件实测：\(measureNote)\n地址：\(url.host ?? "-") · .\(url.pathExtension.isEmpty ? "-" : url.pathExtension.lowercased())"
            )
            if let measured {
                qualityProbeCache[cacheKey] = (measured, Date())
                trimCache(&qualityProbeCache) { $0.at }
                return measured
            }
            // A lossless claim is a claim about the file, and the file could not be read: do not list it.
            // (Spatial / Dolby cannot be checked from the header at all; for those the label is all there is.)
            if label == "flac" || label == "flac24bit" { return nil }
            if label != "unknown" {
                qualityProbeCache[cacheKey] = (label, Date())
                trimCache(&qualityProbeCache) { $0.at }
            }
            return label
        } catch {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音质探测",
                message: "\(track.name) · 请求 \(requested) 失败",
                detail: "音源：\(engine.sourceName)　平台：\(platform)　原因：\(error.localizedDescription)"
            )
            return nil
        }
    }

    private func probeQualityNames(
        engine: SourceEngine,
        platform: String,
        track: Track,
        declared: [String]
    ) async -> Set<String> {
        guard await activate(engine, waitTime: Self.qualityProbeTimeout) else { return [] }
        let all = declared.isEmpty ? ["128k"] : declared
        let startedAt = Date()
        let premiumFloor = Self.qualityRank("flac")
        let premium = all.filter { Self.qualityRank($0) >= premiumFloor }
        let everyday = all.filter { Self.qualityRank($0) < premiumFloor }

        var verified = Set<String>()
        // Stage 1: the tiers worth knowing about. A lossless / Hi-Res / Spatial file answers for every lower
        // tier too, so 320k and 128k are not probed (and not logged) at all when one of these is confirmed.
        if !premium.isEmpty {
            verified = await probeBatch(engine: engine, platform: platform, track: track, tiers: premium,
                                        allDeclared: all, budget: everyday.isEmpty ? 2.0 : 1.4)
            if verified.contains(where: { Self.qualityRank($0) >= premiumFloor }) {
                verified.formUnion(everyday.map(Self.normalizedQuality))
                return verified
            }
        }
        // Stage 2: nothing premium: find out which of the everyday tiers the song really has.
        let remaining = max(0.6, 2.0 - Date().timeIntervalSince(startedAt))
        verified.formUnion(await probeBatch(engine: engine, platform: platform, track: track,
                                            tiers: everyday.isEmpty ? all : everyday,
                                            allDeclared: all, budget: remaining))
        return verified
    }

    /// Probes the given tiers at the same time and returns what has been confirmed when all answered or the
    /// budget (seconds) ran out.
    private func probeBatch(
        engine: SourceEngine,
        platform: String,
        track: Track,
        tiers: [String],
        allDeclared: [String],
        budget: TimeInterval
    ) async -> Set<String> {
        guard !tiers.isEmpty else { return [] }
        let box = QualityProbeBox(count: tiers.count)
        var tasks: [Task<Void, Never>] = []
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            box.continuation = continuation
            for requested in tiers {
                tasks.append(Task { @MainActor [weak self] in
                    if let self, !Task.isCancelled,
                       let actual = await self.probeQualityName(
                        engine: engine,
                        platform: platform,
                        track: track,
                        requested: requested,
                        requestedQualities: allDeclared
                       ) {
                        box.verified.insert(actual)
                    }
                    box.remaining -= 1
                    if box.remaining <= 0 { box.finish() }
                })
            }
            tasks.append(Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
                box.finish()
            })
        }
        tasks.forEach { $0.cancel() }
        return box.verified
    }

    private func isValidAudioURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Return the qualities that can safely be requested for this track.
    ///
    /// LX source `qualitys` describes the source adapter's capabilities, while
    /// catalogue file sizes describe the individual song.  Use both when the
    /// catalogue knows the song.  When it does not, the declaration is only a
    /// probe candidate; `probeQualityNames` must receive a matching URL and
    /// returned quality before the tier reaches the UI.
    /// Like `supportedQualityNames`, but an unknown capability stays unknown (empty) instead of being
    /// pretended to be "128k only": playback then asks for the tier the user chose and walks down from there.
    private func supportedQualityNamesForPlayback(for track: Track, platform: String,
                                                  qualityCapabilities: [String: [String]]) -> [String] {
        let order = Self.qualityOrder
        let declared = qualityCapabilities[platform, default: []]
            .map { Self.normalizedQuality($0) }
            .filter { order.contains($0) }
        let concrete = Self.qualityNames(for: track)
        if declared.isEmpty { return order.filter(concrete.contains) }
        let sourceNames = order.filter(declared.contains)
        if !concrete.isEmpty { return order.filter { sourceNames.contains($0) && concrete.contains($0) } }
        return sourceNames
    }

    private func supportedQualityNames(for track: Track, platform: String,
                                       qualityCapabilities: [String: [String]]) -> [String] {
        let order = Self.qualityOrder
        let declared = qualityCapabilities[platform, default: []]
            .map { Self.normalizedQuality($0) }
            .filter { order.contains($0) }
        let sourceNames = declared.isEmpty ? ["128k"] : order.filter(declared.contains)
        let concrete = Self.qualityNames(for: track)

        if !concrete.isEmpty {
            return order.filter { sourceNames.contains($0) && concrete.contains($0) }
        }

        return sourceNames
    }

    /// Preserve the token expected by the selected LX script. The UI treats
    /// aliases such as master/jymaster as one tier, but the request keeps the
    /// exact token advertised by the active source.
    private func protocolQualityToken(_ quality: String, platform: String,
                                      qualityCapabilities: [String: [String]]) -> String {
        let canonical = Self.normalizedQuality(quality)
        if let declared = qualityCapabilities[platform, default: []].first(where: { Self.normalizedQuality($0) == canonical }) {
            return declared
        }
        // Not declared by the source: LX's current protocol names the top tier `master` (`jymaster` is NetEase's
        // old spelling), which is what sources accept for QQ.
        return canonical == "jymaster" ? "master" : quality
    }

    private func musicInfo(for track: Track, platform: String,
                           qualities requestedQualities: [String]? = nil,
                           qualityCapabilities: [String: [String]]) -> [String: Any] {
        // LX's User API receives the legacy MusicInfo object, not Kumone's
        // internal Track. This mirrors LX Mobile's toOldMusicInfo() exactly.
        let songmid = track.sourceMetadata["songmid"]
            ?? track.sourceMetadata["songId"]
            ?? String(track.id)
        let albumID = track.sourceMetadata["albumId"] ?? String(track.album.id)
        let canonicalQualities = requestedQualities?.isEmpty == false
            ? requestedQualities!
            : (Self.qualityNames(for: track).isEmpty ? ["128k"] : Self.qualityNames(for: track))
        let qualities = canonicalQualities.map { protocolQualityToken($0, platform: platform, qualityCapabilities: qualityCapabilities) }
        let qualityInfo = canonicalQualities.enumerated().map { index, canonical in
            let protocolToken = qualities[index]
            let size = track.sourceMetadata["lx.quality.\(canonical).size"]
                ?? track.sourceMetadata["lx.quality.\(protocolToken).size"]
                ?? ""
            return ["type": protocolToken, "size": size] as [String: Any]
        }
        let qualityMap = Dictionary(uniqueKeysWithValues: canonicalQualities.enumerated().map { index, canonical in
            let protocolToken = qualities[index]
            let size = track.sourceMetadata["lx.quality.\(canonical).size"]
                ?? track.sourceMetadata["lx.quality.\(protocolToken).size"]
                ?? ""
            return (protocolToken, ["size": size] as [String: Any])
        })
        var info: [String: Any] = [
            "name": track.name,
            "singer": track.artistNames,
            "source": platform,
            "songmid": songmid,
            // Many scripts resolve their `{id}` placeholder from
            // `id` alone; LX Mobile's MusicInfo carries the same
            // value under both keys.
            "id": songmid,
            "interval": String(format: "%02d:%02d", Int(track.duration) / 60, Int(track.duration) % 60),
            "albumName": track.album.name,
            "img": track.album.picUrl ?? "",
            "typeUrl": [:] as [String: String],
            "albumId": albumID,
            "types": qualityInfo,
            "_types": qualityMap,
        ]
        switch platform {
        case "tx":
            info["songId"] = Int(track.sourceMetadata["id"] ?? "") ?? track.id
            info["strMediaMid"] = track.sourceMetadata["strMediaMid"]?.isEmpty == false
                ? track.sourceMetadata["strMediaMid"]!
                : (track.sourceMetadata["media_mid"] ?? "")
            info["albumMid"] = track.sourceMetadata["albumMid"] ?? ""
        case "kg":
            // LX Kugou musicInfo keys on the file hash.
            let hash = track.sourceMetadata["hash"] ?? ""
            if !hash.isEmpty {
                info["hash"] = hash
                info["songmid"] = hash
                info["id"] = hash
            }
            if let hash320 = track.sourceMetadata["hash320"] { info["hash320"] = hash320 }
            if let hashflac = track.sourceMetadata["hashflac"] { info["hashflac"] = hashflac }
            if let albumAudioID = track.sourceMetadata["albumAudioID"],
               !albumAudioID.isEmpty { info["albumAudioID"] = albumAudioID }
            info["albumId"] = track.sourceMetadata["albumId"] ?? albumID
        case "kw":
            // LX Kuwo musicInfo keys on the rid, with the
            // copyright id alongside.
            let rid = track.sourceMetadata["copyrightId"]
                ?? track.sourceMetadata["songmid"] ?? ""
            if !rid.isEmpty {
                info["songmid"] = rid
                info["id"] = rid
            }
            info["copyrightId"] = rid
            info["albumId"] = track.sourceMetadata["albumId"] ?? albumID
        default:
            break
        }
        return info
    }

    private static func qualityNames(for track: Track) -> [String] {
        let order = Self.qualityOrder
        let concrete = order.filter { quality in
            guard let value = track.sourceMetadata["lx.quality.\(quality).size"] else { return false }
            return hasPositiveFileSize(value)
        }
        return concrete
    }

    private static func hasPositiveFileSize(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              let match = normalized.range(of: #"^[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression),
              let number = Double(String(normalized[match])), number > 0 else { return false }
        return true
    }

    /// The protocol token for a picker tier. Accepts both the
    /// `AudioQuality.rawValue` vocabulary (`master`) and the LX
    /// token vocabulary (`jymaster`) so no caller can silently
    /// cap a master ask at 320k by speaking the other one.
    private static func requestedToken(for quality: String) -> String {
        switch quality.lowercased() {
        case "master", "jymaster", "master_quality", "master-quality": return "jymaster"
        case "atmos": return "atmos"
        case "dolby": return "dolby"
        case "surround", "sky": return "surround"
        case "standard", "128k", "128": return "128k"
        case "higher", "exhigh", "320k", "320", "192k": return "320k"
        case "lossless", "flac": return "flac"
        case "hires", "flac24bit", "flac24": return "flac24bit"
        default: return "320k"
        }
    }

    private static func lxQuality(for quality: String, supported: [String]) -> String {
        let requested = requestedToken(for: quality)
        guard !supported.isEmpty else { return "128k" }
        let order = Self.qualityOrder
        guard let requestedIndex = order.firstIndex(of: Self.normalizedQuality(requested)) else { return supported[0] }
        // Highest supported tier at or below the request; when every
        // supported tier is above it, the lowest supported tier is
        // the closest step (never an arbitrary list head).
        return order[...requestedIndex].reversed().first(where: supported.contains)
            ?? supported.min(by: { Self.qualityRank($0) < Self.qualityRank($1) })
            ?? "128k"
    }
    private static func qualityRank(_ value: String) -> Int {
        qualityOrder.firstIndex(of: normalizedQuality(value)) ?? -1
    }
    private static func normalizedQuality(_ value: String) -> String {
        let value = value.lowercased().replacingOccurrences(of: " ", with: "")
        switch value {
        case "128", "128k", "mp3": return "128k"
        case "320", "320k": return "320k"
        case "flac", "lossless", "ape": return "flac"
        case "flac24", "flac24bit", "hires", "highres": return "flac24bit"
        case "master", "jymaster", "master_quality", "master-quality": return "jymaster"
        case "atmos", "immersive": return "atmos"
        case "dolby", "dolby-atmos", "dolbyatmos": return "dolby"
        case "surround", "spatial", "spatial-audio": return "surround"
        default: return value
        }
    }
    private static func resolvedQuality(data: [String: Any], requested: String,
                                       available: [String]) -> String {
        let returned = (data["type"] as? String)
            ?? (data["quality"] as? String)
            ?? (data["format"] as? String)
        // A few adapters return a quality label from their global capability
        // table while the song response contains the real bitrate. Prefer the
        // track-level bitrate whenever it is available.
        if let bitrate = responseBitrate(data) {
            let bitrateQuality: String
            switch bitrate {
            // A bitrate alone cannot prove 24-bit depth (CD FLAC
            // runs at 1411 kbps): cap the claim at lossless and
            // let the file measurement upgrade it to Hi-Res when
            // the header actually says so.
            case 600_000...: bitrateQuality = "flac"
            case 300_000..<600_000: bitrateQuality = "320k"
            // The app has no separate 192-kbps picker tier.  Keep the
            // response below 320 kbps on the safe standard label rather than
            // claiming the 320-kbps `higher` alias.
            case 160_000..<300_000: bitrateQuality = "128k"
            default: bitrateQuality = "128k"
            }
            return normalizedQuality(bitrateQuality)
        }
        // If a User API omits the returned tier we cannot truthfully label a
        // URL as Atmos/Hi-Res. Keep the result explicitly unknown; the caller
        // can still play the URL but must warn instead of showing a fake tier.
        guard let returned else { return "unknown" }
        let normalized = normalizedQuality(returned)
        // Do not fall back to the requested tier here. That was the source of
        // false "无损/母带" labels: a source could return a 128K URL (or an
        // unknown tier) while the caller had requested FLAC/Hi-Res, and this
        // method would then report the request as if it were the response.
        // The picker may still show capabilities, but the playing track must
        // only show a tier explicitly returned by this request.
        guard Self.qualityOrder.contains(normalized),
              available.contains(normalized) || normalized == "128k" else {
            return "unknown"
        }
        return normalized
    }

    private static func responseBitrate(_ data: [String: Any]) -> Int? {
        for key in ["br", "bitrate", "bit_rate", "bitrate_kbps"] {
            if let value = data[key] as? NSNumber {
                let raw = value.doubleValue
                guard raw > 0 else { continue }
                return Int(raw < 1_000 ? raw * 1_000 : raw)
            }
            if let value = data[key] as? String,
               let raw = Double(value), raw > 0 {
                return Int(raw < 1_000 ? raw * 1_000 : raw)
            }
        }
        return nil
    }

    /// Extracts the playable URL from a musicUrl response. The
    /// LX protocol's musicUrl returns a bare URL string; most
    /// bridges wrap it as `data.url`, but a script (or bridge)
    /// that passes the string through must still play instead
    /// of failing as an invalid URL.
    private static func audioURLAndData(from response: [String: Any]) -> (url: URL, data: [String: Any]?)? {
        func validURL(_ value: Any?) -> URL? {
            guard let text = value as? String,
                  let url = URL(string: text),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return nil }
            return url
        }
        if let data = response["data"] as? [String: Any] {
            if let url = validURL(data["url"]) ?? validURL(data["URL"]) ?? validURL(data["link"]) {
                return (url, data)
            }
        }
        if let url = validURL(response["data"]) {
            return (url, nil)
        }
        if let url = validURL(response["url"]) {
            return (url, response["data"] as? [String: Any])
        }
        return nil
    }

    private static func isPreviewResponse(_ data: [String: Any],
                                          expectedDuration: TimeInterval) -> Bool {
        guard expectedDuration >= 60 else { return false }
        let keys = ["duration", "durationMs", "duration_ms", "time", "playTime", "play_time"]
        let milliseconds: Double? = keys.lazy.compactMap { key in
            if let value = data[key] as? NSNumber { return value.doubleValue }
            if let value = data[key] as? String { return Double(value) }
            return nil
        }.first
        guard let milliseconds, milliseconds > 0 else { return false }
        let seconds = milliseconds > 1_000 ? milliseconds / 1_000 : milliseconds
        return seconds <= 35 || seconds < expectedDuration * 0.6
    }
}

private extension String {
    var lxFormEncoded: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}

private func md5Hex(_ value: String) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
    let data = Data(value.utf8)
    data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &digest) }
    return digest.map { String(format: "%02x", $0) }.joined()
}

private func aesEncrypt(input: String, key: String, iv: String, mode: String) -> String {
    guard let inputData = Data(base64Encoded: input), let keyData = Data(base64Encoded: key) else { return "" }
    let ivData = Data(base64Encoded: iv) ?? Data(repeating: 0, count: kCCBlockSizeAES128)
    let options: CCOptions = mode == "AES"
        ? CCOptions(kCCOptionECBMode)
        : CCOptions(kCCOptionPKCS7Padding)
    var output = [UInt8](repeating: 0, count: inputData.count + kCCBlockSizeAES128)
    var moved = 0
    let status = inputData.withUnsafeBytes { inputBuffer in
        keyData.withUnsafeBytes { keyBuffer in
            ivData.withUnsafeBytes { ivBuffer in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), options,
                        keyBuffer.baseAddress, keyData.count, mode == "AES" ? nil : ivBuffer.baseAddress,
                        inputBuffer.baseAddress, inputData.count, &output, output.count, &moved)
            }
        }
    }
    guard status == kCCSuccess else { return "" }
    return Data(output.prefix(moved)).base64EncodedString()
}

private func rsaEncrypt(input: String, publicKey: String, padding: String) -> String {
    guard let inputData = Data(base64Encoded: input), let keyData = Data(base64Encoded: publicKey) else { return "" }
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                       kSecAttrKeyClass: kSecAttrKeyClassPublic]
    guard let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, nil) else { return "" }
    let algorithm: SecKeyAlgorithm = padding == "RSA/ECB/NoPadding" ? .rsaEncryptionRaw : .rsaEncryptionOAEPSHA1
    guard let encrypted = SecKeyCreateEncryptedData(key, algorithm, inputData as CFData, nil) as Data? else { return "" }
    return encrypted.base64EncodedString()
}
#endif

/// Looks at the first bytes of an audio URL to tell what it really is, instead of trusting a label.
enum RemoteAudioInspector {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    /// What a head probe learned. `unreachable` means the link
    /// itself is dead (HTTP error, connection failure, or a
    /// body too short to be audio): AVPlayer would fail on it
    /// too, so the race should reject the URL instead of
    /// winning on its label. `inconclusive` means the head
    /// merely did not answer in time or was not recognised:
    /// the label may still start playback.
    enum HeadMeasureResult: Sendable {
        case tier(String)
        case unreachable
        case inconclusive
    }

    /// Measures a canonical tier ("flac24bit", "flac", "320k",
    /// "128k") from the file head. `timeout` bounds the whole
    /// probe so playback resolution never waits on a slow CDN
    /// just to verify a label; a probe that times out is
    /// `inconclusive`, never `unreachable`.
    static func measure(of url: URL, duration: TimeInterval,
                        timeout: TimeInterval = 8) async -> HeadMeasureResult {
        await withTaskGroup(of: HeadMeasureResult.self) { group in
            group.addTask { await measureHead(of: url, duration: duration) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return .inconclusive
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? .inconclusive
        }
    }

    private enum HeadFetch {
        case head([UInt8], HTTPURLResponse)
        case unreachable
        case inconclusive
    }

    private static func measureHead(of url: URL, duration: TimeInterval) async -> HeadMeasureResult {
        // Some CDNs refuse Range requests (403/416) yet serve
        // the file fine to a plain GET — the same GET AVPlayer
        // will make. Retry once without Range before giving up
        // on the measurement.
        if case .head(let head, let http) = await fetchHead(of: url, ranged: true) {
            return classifyHead(head, http: http, duration: duration).map(HeadMeasureResult.tier) ?? .inconclusive
        }
        switch await fetchHead(of: url, ranged: false) {
        case .head(let head, let http):
            return classifyHead(head, http: http, duration: duration).map(HeadMeasureResult.tier) ?? .inconclusive
        case .unreachable:
            return .unreachable
        case .inconclusive:
            return .inconclusive
        }
    }

    private static func fetchHead(of url: URL, ranged: Bool) async -> HeadFetch {
        var request = URLRequest(url: url)
        if ranged { request.setValue("bytes=0-131071", forHTTPHeaderField: "Range") }
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")
        // Stream and stop after the first 128 KB: a server that ignores Range would otherwise send the whole file.
        let stream: URLSession.AsyncBytes
        let http: HTTPURLResponse
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return .inconclusive }
            stream = bytes
            http = httpResponse
        } catch let error as URLError {
            return error.code == .timedOut || error.code == .cancelled ? .inconclusive : .unreachable
        } catch {
            return .inconclusive
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            // Range refusals get the plain-GET retry; any other
            // HTTP failure means the link is dead.
            if ranged, http.statusCode == 403 || http.statusCode == 416 { return .inconclusive }
            return .unreachable
        }
        var head: [UInt8] = []
        do {
            for try await byte in stream {
                head.append(byte)
                if head.count >= 131_072 { break }
            }
        } catch let error as URLError {
            if head.count < 32 {
                return error.code == .timedOut || error.code == .cancelled ? .inconclusive : .unreachable
            }
        } catch {
            if head.count < 32 { return .inconclusive }
        }
        // A complete body shorter than any audio header is an
        // error page or an empty file, not a slow file.
        guard head.count >= 32 else { return .unreachable }
        return .head(head, http)
    }

    private static func classifyHead(_ head: [UInt8], http: HTTPURLResponse, duration: TimeInterval) -> String? {
        // Skip an ID3v2 tag before container checks: tagged
        // FLAC/MP3 files otherwise classify by the tag, and a
        // tagged FLAC was misread as MP3 and bucketed by
        // bitrate into a lossy tier.
        var offset = 0
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            let tagSize = (Int(head[6] & 0x7F) << 21) | (Int(head[7] & 0x7F) << 14)
                | (Int(head[8] & 0x7F) << 7) | Int(head[9] & 0x7F)
            let hasFooter = head[5] & 0x10 != 0
            let candidate = 10 + tagSize + (hasFooter ? 10 : 0)
            if candidate > 0, candidate + 32 <= head.count { offset = candidate }
        }
        let data = Array(head.dropFirst(offset))
        let bytes = Array(data.prefix(64))

        // FLAC: "fLaC", then the STREAMINFO block carries sample rate, channels and bit depth.
        if bytes.starts(with: [0x66, 0x4C, 0x61, 0x43]) {
            let rate = (Int(bytes[18]) << 12) | (Int(bytes[19]) << 4) | (Int(bytes[20]) >> 4)
            let channels = ((Int(bytes[20]) >> 1) & 7) + 1
            let bits = (((Int(bytes[20]) & 1) << 4) | (Int(bytes[21]) >> 4)) + 1
            guard rate > 0 else { return nil }
            return losslessTier(channels: channels, bits: bits, rate: rate)
        }

        // WAV: RIFF header; the fmt chunk (format, channels,
        // rate, bits) is located by scanning, since other chunks
        // may precede it.
        if bytes.starts(with: [0x52, 0x49, 0x46, 0x46]),
           data.count >= 44,
           Array(data[8..<12]) == [0x57, 0x41, 0x56, 0x45],
           let fmt = findFourCC([0x66, 0x6D, 0x74, 0x20], in: data),
           fmt + 24 <= data.count {
            // fmt body from the fourcc: size u32, format u16,
            // channels u16, sample rate u32, byte rate u32, block
            // align u16, bits per sample u16 (little-endian).
            let channels = Int(data[fmt + 10]) | (Int(data[fmt + 11]) << 8)
            let rate = Int(data[fmt + 12]) | (Int(data[fmt + 13]) << 8) | (Int(data[fmt + 14]) << 16) | (Int(data[fmt + 15]) << 24)
            let bits = Int(data[fmt + 22]) | (Int(data[fmt + 23]) << 8)
            guard rate > 0, channels > 0 else { return nil }
            return losslessTier(channels: channels, bits: bits, rate: rate)
        }

        // MP4/M4A: the ftyp box proves the container; the codec
        // sample entry inside moov (when it sits in the head)
        // proves the format. ALAC is lossless, E-AC-3 is Dolby,
        // AC-3 is surround, AAC falls back to bitrate buckets.
        // The scan stops at mdat so compressed audio bytes can
        // never impersonate a codec fourcc.
        if data.count >= 12, Array(data[4..<8]) == [0x66, 0x74, 0x79, 0x70] {
            let scanLimit = findFourCC([0x6D, 0x64, 0x61, 0x74], in: data) ?? data.count
            if let alac = findFourCC([0x61, 0x6C, 0x61, 0x63], in: data, limit: scanLimit) {
                // Sample entry layout from the fourcc: channels
                // u16 at +20, sample size (bit depth) u16 at +22,
                // sample rate 16.16 fixed u32 at +28 (big-endian).
                if alac + 32 <= data.count {
                    let channels = (Int(data[alac + 20]) << 8) | Int(data[alac + 21])
                    let bits = (Int(data[alac + 22]) << 8) | Int(data[alac + 23])
                    let rate = ((Int(data[alac + 28]) << 24) | (Int(data[alac + 29]) << 16)
                        | (Int(data[alac + 30]) << 8) | Int(data[alac + 31])) >> 16
                    if rate > 0, channels > 0 {
                        return losslessTier(channels: channels, bits: bits, rate: rate)
                    }
                }
                return "flac"
            }
            if findFourCC([0x66, 0x4C, 0x61, 0x43], in: data, limit: scanLimit) != nil { return "flac" }
            if findFourCC([0x65, 0x63, 0x2D, 0x33], in: data, limit: scanLimit) != nil { return "dolby" }
            if findFourCC([0x61, 0x63, 0x2D, 0x33], in: data, limit: scanLimit) != nil { return "surround" }
            guard findFourCC([0x6D, 0x70, 0x34, 0x61], in: data, limit: scanLimit) != nil else { return nil }
            return lossyTier(totalBytes: totalLength(of: http, received: data.count), duration: duration)
        }

        // Ogg (Opus/Vorbis): lossy, judged by bitrate.
        if bytes.starts(with: [0x4F, 0x67, 0x67, 0x53]) {
            return lossyTier(totalBytes: totalLength(of: http, received: data.count), duration: duration)
        }

        // MP3: bitrate = bytes * 8 / seconds, which needs the total length and the duration.
        // A bare 0xFFEx sync also matches encrypted or random
        // heads; require a plausible frame header (valid
        // version/layer, bitrate and sample-rate indices).
        guard bytes.count >= 3, bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0,
              (bytes[1] >> 3) & 0x03 != 0x01, (bytes[1] >> 1) & 0x03 != 0x00,
              bytes[2] >> 4 != 0x0F, (bytes[2] >> 2) & 0x03 != 0x03 else { return nil }
        return lossyTier(totalBytes: totalLength(of: http, received: head.count), duration: duration)
    }

    /// Only what the header proves: more than two channels is surround, 24-bit at 176.4 kHz or
    /// above is Master-class, any other 24-bit / high-rate file is Hi-Res, the rest is CD lossless.
    /// A stereo 24-bit file is never "Spatial", whatever the source calls it.
    private static func losslessTier(channels: Int, bits: Int, rate: Int) -> String {
        if channels >= 3 { return "surround" }
        if bits >= 24, rate >= 176_400 { return "jymaster" }
        return (bits >= 24 || rate > 48_000) ? "flac24bit" : "flac"
    }

    private static func lossyTier(totalBytes: Int?, duration: TimeInterval) -> String? {
        guard duration >= 30, let totalBytes, totalBytes > 0 else { return nil }
        let bitrate = Double(totalBytes) * 8 / duration
        return bitrate >= 280_000 ? "320k" : "128k"
    }

    private static func findFourCC(_ fourCC: [UInt8], in data: [UInt8], limit: Int? = nil) -> Int? {
        let end = min(limit ?? data.count, data.count)
        guard fourCC.count == 4, end >= 4 else { return nil }
        for index in 0...(end - 4) {
            if data[index] == fourCC[0], data[index + 1] == fourCC[1],
               data[index + 2] == fourCC[2], data[index + 3] == fourCC[3] {
                return index
            }
        }
        return nil
    }

    private static func totalLength(of response: HTTPURLResponse, received: Int) -> Int? {
        if let range = response.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int(total) { return value }
        if response.statusCode == 200, response.expectedContentLength > 0 {
            return Int(response.expectedContentLength)
        }
        return nil
    }
}

/// Collects probe answers and lets the first of "all done" / "time is up" release the waiting caller.
@MainActor
private final class QualityProbeBox {
    var verified = Set<String>()
    var remaining: Int
    var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    init(count: Int) { remaining = count }

    func finish() {
        guard !finished else { return }
        finished = true
        continuation?.resume()
        continuation = nil
    }
}

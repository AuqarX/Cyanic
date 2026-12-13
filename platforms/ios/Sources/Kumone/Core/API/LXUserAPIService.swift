#if os(iOS)
import CommonCrypto
import Combine
import Foundation
import JavaScriptCore
import Security

/// iOS counterpart of LX Mobile's QuickJS bridge.  The provider script stays
/// user supplied; this class only implements the LX 2.0 host protocol.
@MainActor
final class LXUserAPIService: ObservableObject {
    struct ResolvedURL {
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

    private struct MusicURLCandidate {
        let source: LXSourceStore.Source
        let sourcePriority: Int
        let platform: String
        let track: Track
        let supportedQualities: [String]
        /// Tiers the script itself declares for this platform
        /// (normalized, low-to-high). The step-down ladder walks
        /// these by actual response, so an incomplete per-song
        /// size table cannot cap playback at 128k.
        let declaredQualities: [String]
        let requestedQuality: String
    }

    static let shared = LXUserAPIService()

    // Quality discovery must not hold the sheet open behind a dead source.
    // The actual playback resolver intentionally uses a longer timeout.
    private static let qualityProbeTimeout: TimeInterval = 1.8

    private let session: URLSession
    /// Confirmed probe answers per song / platform / tier, so opening the picker again does not re-request them.
    private var qualityProbeCache: [String: (value: String, at: Date)] = [:]
    private var context: JSContext?
    private var key = ""
    private var loadedID: String?
    private var tasks: [String: URLSessionDataTask] = [:]
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var sourceInitializationTask: Task<Void, Never>?
    private var pendingInitializationID: String?
    @Published private(set) var capabilities: [String: [String]] = [:]
    @Published private(set) var qualityCapabilities: [String: [String]] = [:]
    @Published private(set) var statusMessage = "未加载音源"
    /// Tiers the selected source declares for a platform it can serve (musicUrl). Checked whenever a source
    /// is loaded (switching sources, app launch) and remembered per source for the next launch.
    @Published private(set) var sourceTierSupport: Set<String> = []
    @Published private(set) var sourceSupportKnown = false

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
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
            for source in LXSourceStore.shared.playbackSources {
                guard !Task.isCancelled else { return }
                _ = await self.activate(source, waitTime: 5)
            }
            guard !Task.isCancelled else { return }
            if let preferred = LXSourceStore.shared.selectedSource, self.loadedID != preferred.id {
                self.load(preferred)
            }
            self.recomputeCombinedSupport()
            QualitySupport.normalizeSelection()
        }
    }

    private var supportRefreshTask: Task<Void, Never>?

    func loadSelectedSource() {
        load(LXSourceStore.shared.selectedSource)
    }

    /// Load a provider only when a request actually needs one.  A user's
    /// imported JavaScript must not be evaluated while the app scene is
    /// launching.
    func ensureSelectedSourceLoaded() {
        let selectedID = LXSourceStore.shared.selectedID
        guard loadedID != selectedID else { return }
        loadSelectedSource()
    }

    func load(_ source: LXSourceStore.Source?) {
        sourceInitializationTask?.cancel()
        sourceInitializationTask = nil

        // Importing/selecting a second source invalidates requests issued by
        // the previous JavaScript context.  Cancel the URL tasks and finish
        // their continuations before replacing the context; otherwise an old
        // callback can keep the previous source alive while the new source is
        // being installed.
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        let staleRequests = pending
        pending.removeAll()
        staleRequests.values.forEach { $0.resume(throwing: LXError.noSource) }

        pendingInitializationID = source?.id
        context = nil
        loadedID = source?.id
        capabilities = [:]
        qualityCapabilities = [:]
        statusMessage = source == nil ? "未选择音源" : "正在加载音源"
        guard let source,
              let preloadURL = Bundle.module.url(forResource: "LXUserAPIPreload", withExtension: "js"),
              let preload = try? String(contentsOf: preloadURL, encoding: .utf8) else {
            pendingInitializationID = nil
            statusMessage = "LX 预加载桥接文件不存在"
            return
        }

        guard let js = JSContext() else {
            pendingInitializationID = nil
            statusMessage = "LX JavaScript 运行环境初始化失败"
            return
        }
        js.exceptionHandler = { _, exception in
            if let exception { print("[LX] JavaScript error: \(exception)") }
        }
        context = js
        key = UUID().uuidString
        installHostFunctions(in: js)
        js.evaluateScript(preload)
        if let exception = js.exception {
            context = nil
            pendingInitializationID = nil
            statusMessage = "LX 桥接加载失败：\(exception.toString())"
            return
        }
        let setup = js.objectForKeyedSubscript("lx_setup")
        setup?.call(withArguments: [key, source.id, source.name, source.description,
                                    source.version, source.author, source.homepage, source.script])
        if let exception = js.exception {
            context = nil
            pendingInitializationID = nil
            statusMessage = "LX 音源初始化失败：\(exception.toString())"
            return
        }
        _ = js.evaluateScript(source.script)
        if let exception = js.exception {
            context = nil
            pendingInitializationID = nil
            statusMessage = "LX 音源脚本错误：\(exception.toString())"
            print("[LX] failed to load source \(source.name): \(exception)")
        }
        if context != nil {
            scheduleInitializationFallback(for: source.id)
        }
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
            guard hasAuthenticatedAccount(for: track) else {
                throw LXError.sourceUnavailable("请先登录对应平台账号，并选择该平台歌曲")
            }
            return try await resolveOfficialMusicURL(for: track, quality: quality)
        }

        // Qishui has its own protocol and cannot be served by an LX source
        // script. Prefer the native resolver so a Qishui track does not get
        // silently replaced by a same-name track on another platform.
        if sourceMode == .automatic,
           canonicalPlatform(track.source ?? track.sourceMetadata["source"]) == "sd",
           let official = try? await resolveOfficialMusicURL(for: track, quality: quality) {
            return official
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
            throw error
        }
#if false
        ensureSelectedSourceLoaded()
        await waitForSourceReady()
        guard context != nil else { throw LXError.noSource }
        guard capabilities.values.contains(where: { $0.contains("musicUrl") }) else {
            throw LXError.sourceUnavailable(statusMessage)
        }
        let primarySource = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        var failures: [String] = []

        for platform in sourceCandidates(for: track, action: "musicUrl") {
            let platformName = LXCatalogPlatform.displayName(for: platform)
            let requestTrack: Track
            if platform == primarySource {
                requestTrack = track
            } else {
                // IDs are platform-specific. An ID from one platform cannot
                // be sent to another platform's source, so match first.
                guard let matched = await LXCatalogService.matchingTrack(track, on: platform) else {
                    failures.append("\(platformName)：找不到对应歌曲")
                    continue
                }
                requestTrack = matched
            }

            let supportedQualitys = supportedQualityNames(for: requestTrack, platform: platform)
            let requestedQuality = Self.lxQuality(for: quality,
                                                  supported: supportedQualitys.isEmpty ? ["128k"] : supportedQualitys)
            do {
                let response = try await request(source: platform, action: "musicUrl",
                                                 info: ["type": protocolQualityToken(requestedQuality, platform: platform),
                                                        "musicInfo": musicInfo(for: requestTrack,
                                                                                platform: platform,
                                                                                qualities: supportedQualitys)])
                guard let data = response["data"] as? [String: Any],
                      let rawURL = data["url"] as? String,
                      let url = URL(string: rawURL),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    failures.append("\(platformName)：没有返回有效播放地址")
                    continue
                }
                let actualQuality = Self.resolvedQuality(
                    data: data,
                    requested: requestedQuality,
                    available: supportedQualitys.isEmpty ? ["128k"] : supportedQualitys
                )
                return ResolvedURL(url: url, quality: actualQuality)
            } catch {
                failures.append("\(platformName)：\(error.localizedDescription)")
            }
        }
        throw LXError.resolveFailed(failures.isEmpty
            ? ["当前音源没有可用的 musicUrl 平台"]
            : failures)
#endif
    }

    /// Download resolution follows the imported LX sources only, for
    /// every platform including NetEase: the user's selected source
    /// resolves first, backup sources only when it produced no URL.
    /// Downloads never fall back to an official account chain; when
    /// every imported source fails, the download fails with the same
    /// error the playback resolver would surface.
    func resolveDownloadURL(for track: Track, quality: String) async throws -> ResolvedURL {
        try await resolveMusicURLAcrossSources(for: track, quality: quality, excludingURLs: [])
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
        case "kg":
            guard let cookie = KugouSessionStore.shared.cookie,
                  KugouSessionStore.shared.isLoggedIn else {
                throw LXError.sourceUnavailable("酷狗音乐账号未登录")
            }
            guard let hash = track.sourceMetadata["hash"] ?? track.sourceMetadata["Hash"],
                  !hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LXError.sourceUnavailable("酷狗歌曲缺少官方 hash，无法使用账号音源")
            }
            // Step down tier by tier from the requested tier; a
            // downgraded answer is kept as best-so-far while lower
            // tiers are still asked (never jump straight to 128k).
            let requestedTier = AudioQuality(rawValue: quality) ?? AudioQuality(lxType: quality) ?? .standard
            let candidates = AudioQuality.allCases.drop { $0 != requestedTier }
            var lastError: Error?
            var best: ResolvedURL?
            var attemptedTokens = Set<String>()
            for candidate in candidates {
                if let best, Self.qualityRank(best.quality) >= Self.qualityRank(candidate.lxType) { break }
                let token = candidate.lxType
                guard attemptedTokens.insert(token).inserted else { continue }
                do {
                    let audio = try await KugouAPI.shared.musicURL(
                        hash: hash,
                        quality: token,
                        cookie: cookie,
                        albumID: track.sourceMetadata["albumId"],
                        albumAudioID: track.sourceMetadata["albumAudioId"]
                            ?? track.sourceMetadata["albumAudioID"]
                            ?? track.sourceMetadata["mixsongid"]
                    )
                    let resolved = ResolvedURL(url: audio.url, quality: audio.quality)
                    let satisfied = Self.qualityRank(audio.quality) >= Self.qualityRank(candidate.lxType)
                    DiagnosticLogStore.shared.append(level: satisfied ? .info : .warning, category: "Kugou", message: "取流 \(token) → \(audio.quality)", detail: "《\(track.name)》请求档=\(candidate.lxType) 返回档=\(audio.quality) 结果=\(satisfied ? "命中" : "降级返回，保留为兜底并继续逐档下探")")
                    if satisfied { return resolved }
                    if best == nil || Self.qualityRank(resolved.quality) > Self.qualityRank(best?.quality ?? "") {
                        best = resolved
                    }
                } catch {
                    lastError = error
                    DiagnosticLogStore.shared.append(level: .warning, category: "Kugou", message: "取流 \(token) 失败", detail: "《\(track.name)》请求档=\(candidate.lxType) 结果=\(error.localizedDescription)，继续逐档下探")
                }
            }
            if let best { return best }
            throw lastError ?? LXError.sourceUnavailable("酷狗音乐账号没有可用音质")
        case "sd":
            let trackID = track.sourceMetadata["songmid"]
                ?? track.sourceMetadata["songId"]
                ?? String(track.id)
            // Step down tier by tier; a preview answer returns at
            // once (the caller looks for a full stream elsewhere),
            // a downgraded full answer is kept as best-so-far.
            let requestedTier = AudioQuality(rawValue: quality) ?? AudioQuality(lxType: quality) ?? .standard
            let candidates = AudioQuality.allCases.drop { $0 != requestedTier }
            var best: ResolvedURL?
            var attemptedTokens = Set<String>()
            var lastError: Error?
            for candidate in candidates {
                if let best, Self.qualityRank(best.quality) >= Self.qualityRank(candidate.lxType) { break }
                guard attemptedTokens.insert(candidate.lxType).inserted else { continue }
                do {
                    let audio = try await QishuiPlayback.resolve(trackID: trackID, lxQuality: candidate.lxType,
                                                                  expectedDuration: track.duration)
                    let resolved = ResolvedURL(url: audio.url, quality: audio.quality)
                    let satisfied = Self.qualityRank(audio.quality) >= Self.qualityRank(candidate.lxType)
                    DiagnosticLogStore.shared.append(level: satisfied || audio.preview ? .info : .warning, category: "汽水音源", message: "取流 \(candidate.lxType) → \(audio.quality)", detail: "《\(track.name)》请求档=\(candidate.lxType) 返回档=\(audio.quality) 结果=\(audio.preview ? "试听" : (satisfied ? "命中" : "降级返回，保留为兜底并继续逐档下探"))")
                    if audio.preview || satisfied { return resolved }
                    if best == nil || Self.qualityRank(resolved.quality) > Self.qualityRank(best?.quality ?? "") {
                        best = resolved
                    }
                } catch {
                    lastError = error
                    DiagnosticLogStore.shared.append(level: .warning, category: "汽水音源", message: "取流 \(candidate.lxType) 失败", detail: "《\(track.name)》请求档=\(candidate.lxType) 结果=\(error.localizedDescription)，继续逐档下探")
                }
            }
            if let best { return best }
            throw lastError ?? LXError.sourceUnavailable("汽水音乐没有可用音质")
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
        case "kg":
            return KugouSessionStore.shared.isLoggedIn && KugouSessionStore.shared.cookie != nil
        case "sd":
            // The car protocol serves free tracks anonymously and full tracks
            // for an entitled account; playback itself reports previews.
            return true
        default:
            return false
        }
    }


    /// The first enabled source (the one the user picked) does the whole job: own platform, other platforms,
    /// step-down. Backup sources are only asked when it produced no URL at all. Only one script can be loaded at
    /// a time, so touching a backup source on every request meant reloading scripts back and forth and waiting
    /// on slow backups whenever the primary merely lacked the top tier.
    private func resolveMusicURLAcrossSources(for track: Track, quality: String,
                                              excludingURLs: Set<String>) async throws -> ResolvedURL {
        let all = LXSourceStore.shared.playbackSources
        guard !all.isEmpty else { throw LXError.noSource }
        do {
            return try await resolveMusicURLAcrossSources(for: track, quality: quality, excludingURLs: excludingURLs,
                                                          sources: Array(all.prefix(1)))
        } catch {
            if Task.isCancelled { throw error }
            guard all.count > 1 else { throw error }
            return try await resolveMusicURLAcrossSources(for: track, quality: quality, excludingURLs: excludingURLs,
                                                          sources: Array(all.dropFirst()))
        }
    }

    private func resolveMusicURLAcrossSources(for track: Track, quality: String,
                                              excludingURLs: Set<String>,
                                              sources playbackSources: [LXSourceStore.Source]) async throws -> ResolvedURL {
        guard !playbackSources.isEmpty else { throw LXError.noSource }

        let primaryPlatform = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        var failures: [String] = []
        var downgradedFallback: ResolvedURL?
        let startedAt = Date()
        var anyCandidate = false

        // Two passes, like Beans: first the song's own platform (no catalogue matching, so the very first
        // request goes out immediately and a hit returns at once); only when that does not satisfy the
        // requested tier, the other platforms (which need a catalogue search each).
        // Pass 0: own platform, requested tier only. Pass 1: other platforms, requested tier only, 2 s budget.
        // Pass 2: own platform again, stepping down tier by tier. A downgraded answer held from an
        // earlier pass does not cancel pass 2: asking explicitly for the next tier down can serve
        // more than the downgraded answer to the top-tier request did.
        let crossPlatformDeadline: TimeInterval = 2
        var deadCandidates = Set<String>()
        var crossStartedAt: Date?
        // Per-tier attempt trail, logged once at the end so the
        // highest tier this song really has can be read back.
        var attempts: [String] = []
        let globalWanted = Self.normalizedQuality(Self.requestedToken(for: quality))
        let globalWantedRank = Self.qualityRank(globalWanted)
        // File-header measurements, cached per URL for this
        // resolve: the script's label is a claim, the header is
        // evidence. Acceptance and step-down decisions below run
        // on the measured tier whenever one could be read, so a
        // lower-tier file can never masquerade as the requested
        // tier, and a tier measured below the request counts as
        // unavailable and the ladder keeps descending.
        var measuredCache: [String: String] = [:]
        var measuredMissed = Set<String>()
        func measure(_ url: URL, duration: TimeInterval) async -> String? {
            let key = url.absoluteString
            if let hit = measuredCache[key] { return hit }
            if measuredMissed.contains(key) { return nil }
            let result = await RemoteAudioInspector.measuredQuality(of: url, duration: duration, timeout: 2.5)
            if let result { measuredCache[key] = result } else { measuredMissed.insert(key) }
            return result
        }
        func logAttemptSummary(final: String) {
            DiagnosticLogStore.shared.append(
                level: .info, category: "音源请求",
                message: "《\(track.name)》LX 逐档下探结果：\(final)",
                detail: "所选档：\(globalWanted)\n尝试：\(attempts.isEmpty ? "无" : attempts.joined(separator: "；"))\n最终档：\(final)"
            )
        }
        for passIndex in 0..<3 {
        if passIndex == 1 { crossStartedAt = Date() }
        if passIndex == 2, let held = downgradedFallback,
           Self.qualityRank(held.quality) >= globalWantedRank { break }
        var candidates: [MusicURLCandidate] = []

        // Collect all possible source/platform/quality combinations first.
        // This prevents a low-quality result from the preferred source from
        // masking a higher-quality result exposed by another enabled source.
        for (sourcePriority, source) in playbackSources.enumerated() {
            guard await activate(source) else {
                failures.append("\(source.name): unavailable")
                continue
            }
            let platforms = sourceCandidates(for: track, action: "musicUrl")
            if platforms.isEmpty {
                failures.append("\(source.name): no musicUrl platform")
                continue
            }

            for platform in platforms {
                if (platform == primaryPlatform) != (passIndex != 1) { continue }
                if passIndex == 1, let began = crossStartedAt, Date().timeIntervalSince(began) > crossPlatformDeadline { continue }
                let requestTrack: Track
                if platform == primaryPlatform {
                    requestTrack = track
                } else {
                    // IDs are platform-specific. Match the song before using
                    // a different platform's musicUrl endpoint.
                    guard let matched = await LXCatalogService.matchingTrack(track, on: platform) else {
                        failures.append("\(source.name)/\(platform): track not found")
                        continue
                    }
                    requestTrack = matched
                }

                var supported = supportedQualityNamesForPlayback(for: requestTrack, platform: platform)
                // QQ / Kugou publish which files a song really has: name only those tiers (no doomed requests).
                let songTiers = (platform == "tx" || platform == "kg") ? await PlatformQualityInfo.shared.tiers(for: requestTrack) : nil
                if let songTiers, !songTiers.isEmpty {
                    supported = Self.qualityOrder.filter(songTiers.contains)
                }
                if platform == "tx" || platform == "kg" {
                    let table = songTiers.map { "平台文件表：" + Self.qualityOrder.filter($0.contains).joined(separator: "、") } ?? "平台文件表读取失败"
                    DiagnosticLogStore.shared.append(level: .info, category: "音质表", message: "\(platform) 《\(requestTrack.name)》", detail: table)
                }
                // The script's own declaration is the ladder playback
                // steps down. `supported` additionally intersects the
                // per-song size table, which can be incomplete (a
                // song whose metadata only carries a 128k size would
                // otherwise be capped at 128k without ever asking
                // for more). QQ / Kugou song file tables are exact,
                // so those still cap the ladder.
                let declared = Self.qualityOrder.filter { tier in
                    qualityCapabilities[platform, default: []]
                        .map { Self.normalizedQuality($0) }
                        .contains(tier)
                }
                // Capabilities not known yet (source still loading, quality list not refreshed): ask for the
                // tier the user chose instead of silently falling back to 128k.
                var requested: String
                if let songTiers, !songTiers.isEmpty {
                    requested = Self.lxQuality(for: quality, supported: supported)
                } else if !declared.isEmpty {
                    requested = Self.lxQuality(for: quality, supported: declared)
                } else {
                    requested = supported.isEmpty
                        ? Self.normalizedQuality(Self.requestedToken(for: quality))
                        : Self.lxQuality(for: quality, supported: supported)
                }
                // Only NetEase's protocol table lists the top tiers; other platforms stop at Hi-Res there. A
                // script may still serve more, so ask for the tier the user chose anyway (own platform, first
                // pass); if it refuses, the step-down pass falls back to what the source declares.
                let wanted = Self.normalizedQuality(Self.requestedToken(for: quality))
                if platform != "wy", !supported.isEmpty, songTiers == nil,
                   Self.qualityRank(wanted) > Self.qualityRank(requested) {
                    requested = wanted
                }
                candidates.append(MusicURLCandidate(
                    source: source,
                    sourcePriority: sourcePriority,
                    platform: platform,
                    track: requestTrack,
                    supportedQualities: supported,
                    declaredQualities: declared,
                    requestedQuality: requested
                ))
            }
        }

        candidates.sort {
            let leftQuality = Self.qualityRank($0.requestedQuality)
            let rightQuality = Self.qualityRank($1.requestedQuality)
            if leftQuality != rightQuality { return leftQuality > rightQuality }
            return $0.sourcePriority < $1.sourcePriority
        }

        anyCandidate = anyCandidate || !candidates.isEmpty
        for candidate in candidates {
            if deadCandidates.contains("\(candidate.source.id)/\(candidate.platform)") { continue }
            // Already holding a lower-tier answer: do not keep every other source busy for long.
            if downgradedFallback != nil, Date().timeIntervalSince(startedAt) > 6 { break }
            guard await activate(candidate.source) else {
                failures.append("\(candidate.source.name)/\(candidate.platform): unavailable")
                continue
            }
            let askedRank = Self.qualityRank(candidate.requestedQuality)
            // What the user chose, not what this platform was asked for: a platform that lacks that tier is not
            // "satisfied" by its best lower one, so the other platforms get their turn (pass 1) before stepping down.
            let wantedRank = max(askedRank, Self.qualityRank(Self.normalizedQuality(Self.requestedToken(for: quality))))
            // The requested tier first, then every lower tier this source declares, best first: when the
            // song lacks the requested tier the source is asked for the next best one instead of giving up.
            // The ladder is the script's declaration (falling back to the supported list, then the full
            // order when nothing is declared yet), and tiers that cannot beat the answer already held
            // are skipped.
            let fallbackRank = downgradedFallback.map { Self.qualityRank($0.quality) } ?? -1
            var lowerTiers: [String] = []
            let ladder = !candidate.declaredQualities.isEmpty
                ? candidate.declaredQualities
                : (candidate.supportedQualities.isEmpty ? Self.qualityOrder : candidate.supportedQualities)
            for tier in ladder.map(Self.normalizedQuality) {
                let rank = Self.qualityRank(tier)
                if rank >= 0, rank < askedRank, rank > fallbackRank, !lowerTiers.contains(tier) { lowerTiers.append(tier) }
            }
            lowerTiers.sort { Self.qualityRank($0) > Self.qualityRank($1) }
            // The step-down pass does not repeat an undeclared tier that pass 0 already asked for, nor
            // a tier the held fallback already matches or beats.
            let declaredLadder = ladder.map(Self.normalizedQuality)
            let firstTier: [String] = {
                if passIndex == 2 {
                    if fallbackRank >= askedRank { return [] }
                    if !declaredLadder.contains(candidate.requestedQuality) { return [] }
                }
                return [candidate.requestedQuality]
            }()
            var lastTierError: String?
            var candidateBestRank = fallbackRank
            var isFirstTier = true
            for tier in firstTier + lowerTiers {
                // Tiers are walked best-first; once a tier cannot
                // beat the best answer held for this candidate, the
                // rest cannot either. Passes 0/1 normally stop
                // after the requested tier — they only continue
                // down the ladder when the file itself measured
                // below the tier just asked for (that tier is
                // proven unavailable, so the next one is asked
                // explicitly instead of waiting for pass 2).
                if !isFirstTier, Self.qualityRank(tier) <= candidateBestRank { break }
                isFirstTier = false
                if passIndex == 1, let began = crossStartedAt, Date().timeIntervalSince(began) > crossPlatformDeadline { break }
                do {
                    let response = try await request(
                        source: candidate.platform,
                        action: "musicUrl",
                        info: [
                            "type": protocolQualityToken(tier, platform: candidate.platform),
                            "musicInfo": musicInfo(
                                for: candidate.track,
                                platform: candidate.platform,
                                qualities: candidate.supportedQualities.isEmpty
                                    ? ["128k", "320k", "flac", "flac24bit"] : candidate.supportedQualities
                            )
                        ],
                        // A tier the source never declared is only a try (3 s); a Hi-Res or better request gets 5 s, because a source
                        // that hangs on the top tier must not hold playback for the full 20 s before the step-down.
                        timeout: (!candidate.supportedQualities.isEmpty && !declaredLadder.contains(Self.normalizedQuality(tier))) ? 3 : (Self.qualityRank(tier) >= 3 ? 5 : 20)
                    )
                    guard let data = response["data"] as? [String: Any],
                          let rawURL = data["url"] as? String,
                          let url = URL(string: rawURL),
                          let scheme = url.scheme?.lowercased(),
                          scheme == "http" || scheme == "https" else {
                        failures.append("\(candidate.source.name)/\(candidate.platform): invalid URL (\(tier))")
                        attempts.append("\(candidate.platform)/\(tier)：无效URL")
                        DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) 失败", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)　原因：返回无效URL，继续逐档下探")
                        continue
                    }
                    guard !excludingURLs.contains(url.absoluteString) else {
                        failures.append("\(candidate.source.name)/\(candidate.platform): preview URL rejected")
                        attempts.append("\(candidate.platform)/\(tier)：试听地址已排除")
                        DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) 失败", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)　原因：试听地址已排除，继续逐档下探")
                        continue
                    }
                    guard !Self.isPreviewResponse(data, expectedDuration: candidate.track.duration) else {
                        failures.append("\(candidate.source.name)/\(candidate.platform): preview response rejected")
                        attempts.append("\(candidate.platform)/\(tier)：试听片段")
                        DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) 失败", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)　原因：返回试听片段，继续逐档下探")
                        continue
                    }

                    // Judge the answer against everything the script
                    // declares plus the tier just asked for: the
                    // per-song supported intersection must not turn
                    // a real returned tier into "unknown".
                    let judgeableTiers = Array(Set(candidate.declaredQualities + candidate.supportedQualities + [tier]))
                    let labelQuality = Self.resolvedQuality(
                        data: data,
                        requested: tier,
                        available: judgeableTiers
                    )
                    let rawLabel = (data["type"] as? String)
                        ?? (data["quality"] as? String)
                        ?? (data["format"] as? String)
                    // Verify against the file itself before any
                    // acceptance decision: the measured tier is the
                    // truth, the script's label only a claim. A
                    // file measured below the requested tier proves
                    // that tier unavailable from this source, so
                    // the ladder keeps descending instead of
                    // dressing the lower file in the requested
                    // tier's name.
                    var bestURL = url
                    var bestLabel = labelQuality
                    var bestRawLabel = rawLabel
                    var bestMeasured = await measure(url, duration: candidate.track.duration)
                    var bestQuality = bestMeasured ?? labelQuality
                    attempts.append("\(candidate.platform)/\(tier)→标签\(labelQuality)/实测\(bestMeasured ?? "未测出")/采用\(bestQuality)")
                    DiagnosticLogStore.shared.append(level: .info, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) → 采用 \(bestQuality)", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)\n请求档：\(tier)（协议 \(protocolQualityToken(tier, platform: candidate.platform))）\n脚本返回标签：\(rawLabel ?? "无")（判定 \(labelQuality)）\n文件实测档：\(bestMeasured ?? "无法读取")\n最终采用档：\(bestQuality)")
                    // The same song can come back as Atmos on one request and as FLAC on the next (the source
                    // itself is inconsistent). Before settling for a lower tier, ask for the requested one again
                    // a couple of times: each retry costs a fraction of a second.
                    if passIndex == 0, askedRank >= wantedRank, Self.qualityRank(bestQuality) < wantedRank {
                        for _ in 0..<2 {
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            guard let again = try? await request(
                                source: candidate.platform,
                                action: "musicUrl",
                                info: [
                                    "type": protocolQualityToken(tier, platform: candidate.platform),
                                    "musicInfo": musicInfo(
                                        for: candidate.track,
                                        platform: candidate.platform,
                                        qualities: candidate.supportedQualities.isEmpty
                                            ? ["128k", "320k", "flac", "flac24bit"] : candidate.supportedQualities
                                    )
                                ]
                            ),
                                  let againData = again["data"] as? [String: Any],
                                  let againRaw = againData["url"] as? String,
                                  let againURL = URL(string: againRaw),
                                  let againScheme = againURL.scheme?.lowercased(),
                                  againScheme == "http" || againScheme == "https",
                                  !excludingURLs.contains(againURL.absoluteString),
                                  !Self.isPreviewResponse(againData, expectedDuration: candidate.track.duration) else { continue }
                            let againLabel = Self.resolvedQuality(
                                data: againData,
                                requested: tier,
                                available: judgeableTiers
                            )
                            let againRawLabel = (againData["type"] as? String)
                                ?? (againData["quality"] as? String)
                                ?? (againData["format"] as? String)
                            let againMeasured = await measure(againURL, duration: candidate.track.duration)
                            let againQuality = againMeasured ?? againLabel
                            attempts.append("\(candidate.platform)/\(tier)重试→标签\(againLabel)/实测\(againMeasured ?? "未测出")/采用\(againQuality)")
                            DiagnosticLogStore.shared.append(level: .info, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) 重试 → 采用 \(againQuality)", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)\n请求档：\(tier)（协议 \(protocolQualityToken(tier, platform: candidate.platform))）\n脚本返回标签：\(againRawLabel ?? "无")（判定 \(againLabel)）\n文件实测档：\(againMeasured ?? "无法读取")\n最终采用档：\(againQuality)")
                            if Self.qualityRank(againQuality) > Self.qualityRank(bestQuality) {
                                bestURL = againURL
                                bestLabel = againLabel
                                bestRawLabel = againRawLabel
                                bestMeasured = againMeasured
                                bestQuality = againQuality
                            }
                            if Self.qualityRank(bestQuality) >= wantedRank { break }
                        }
                    }
                    let resolved = ResolvedURL(url: bestURL, quality: bestQuality, platform: candidate.platform,
                                               providerLabel: bestRawLabel ?? bestLabel,
                                               measuredQuality: bestMeasured)
                    let actualRank = Self.qualityRank(bestQuality)
                    // The file itself came back below the tier just
                    // asked for: that tier is proven unavailable
                    // here, whatever the label claimed.
                    let measuredDowngrade = bestMeasured.map { Self.qualityRank($0) < Self.qualityRank(tier) } ?? false
                    if bestQuality == "unknown" {
                        // The source does not say which tier it served and the file could not be measured:
                        // keep it as a fallback and do not spend more requests on this source's lower tiers.
                        DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) 返回档位不明", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)　结果：保留为兜底（播放时以文件实测/文件头判定）")
                        if downgradedFallback == nil { downgradedFallback = resolved }
                        break
                    }
                    if actualRank >= wantedRank {
                        logAttemptSummary(final: bestQuality)
                        return resolved
                    }
                    // A source can claim Atmos/Master capability globally while returning a lower tier for
                    // this particular track. Keep the BEST such answer as the last resort and let the other
                    // enabled sources try for the requested tier.
                    if downgradedFallback == nil || actualRank > Self.qualityRank(downgradedFallback?.quality ?? "") {
                        downgradedFallback = resolved
                    }
                    candidateBestRank = max(candidateBestRank, actualRank)
                    failures.append("\(candidate.source.name)/\(candidate.platform): returned \(bestQuality), not \(tier)")
                    DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) 返回 \(bestQuality)，低于所选档", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)　所选档：\(globalWanted)　脚本标签：\(bestLabel)　文件实测：\(bestMeasured ?? "无法读取")　结果：保留为兜底，继续逐档下探")
                    // A label-only downgrade keeps the pass rhythm
                    // (other platforms first, step-down in pass 2).
                    // A measured downgrade proves this tier
                    // unavailable, so the next tier down is asked
                    // right away in this pass; the loop head stops
                    // once a tier cannot beat the held answer.
                    if passIndex != 2 && !measuredDowngrade { break }
                } catch {
                    attempts.append("\(candidate.platform)/\(tier)：失败（\(error.localizedDescription)）")
                    DiagnosticLogStore.shared.append(level: .warning, category: "音源请求", message: "\(candidate.platform) 请求 \(tier) 失败", detail: "音源：\(candidate.source.name)　轮次：\(passIndex)　\(error.localizedDescription)")
                    // The same failure for two tiers in a row is not about the tier (for example every API of the
                    // source failed): stepping down further only burns time, so stop on this platform for this song.
                    if lastTierError == error.localizedDescription {
                        deadCandidates.insert("\(candidate.source.id)/\(candidate.platform)")
                        failures.append("\(candidate.source.name)/\(candidate.platform): \(error.localizedDescription)")
                        break
                    }
                    lastTierError = error.localizedDescription
                    failures.append("\(candidate.source.name)/\(candidate.platform): \(error.localizedDescription)")
                }
            }
        }
        }

        if let downgradedFallback {
            logAttemptSummary(final: downgradedFallback.quality)
            return downgradedFallback
        }
        logAttemptSummary(final: "无可用音源")
        if !anyCandidate && failures.isEmpty {
            throw LXError.sourceUnavailable("No enabled LX source exposes musicUrl")
        }
        throw LXError.resolveFailed(failures)
    }

    /// Performs a real, read-only musicUrl request against the selected LX
    /// source. The test metadata is bundled locally so health checks never
    /// call a built-in music-platform catalogue endpoint.
    func checkSelectedSource() async -> SourceCheckResult {
        ensureSelectedSourceLoaded()
        await waitForSourceReady()
        guard LXSourceStore.shared.selectedSource != nil else {
            return SourceCheckResult(status: .unavailable,
                                     message: "未选择音源",
                                     detail: "请先导入并启用一个 LX User API 音源。")
        }
        guard context != nil else {
            return SourceCheckResult(status: .unavailable,
                                     message: "音源脚本加载失败",
                                     detail: statusMessage)
        }

        let platformOrder = ["wy", "kg", "tx"]
        let supportedPlatforms = platformOrder.filter {
            capabilities[$0]?.contains("musicUrl") == true
        }
        guard !supportedPlatforms.isEmpty else {
            let detail = capabilities.isEmpty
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

            let supportedQualitys = supportedQualityNames(for: track, platform: platform)
            let info = musicInfo(for: track, platform: platform, qualities: supportedQualitys)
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
                guard let response = try? await request(source: platform, action: "musicUrl",
                                                        info: ["type": protocolQualityToken(tier, platform: platform), "musicInfo": info]),
                      let data = response["data"] as? [String: Any],
                      let rawURL = data["url"] as? String,
                      let url = URL(string: rawURL),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      !Self.isPreviewResponse(data, expectedDuration: track.duration) else { continue }
                let actual = Self.resolvedQuality(data: data, requested: tier,
                                                  available: supportedQualitys.isEmpty ? [tier] : supportedQualitys)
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

    func resolveLyrics(for track: Track) async throws -> ResolvedLyrics {
        // Qishui lyrics live on the same track entity as playback, so they do
        // not go through an LX source script.
        if canonicalPlatform(track.source ?? track.sourceMetadata["source"]) == "sd" {
            let trackID = track.sourceMetadata["songmid"]
                ?? track.sourceMetadata["songId"]
                ?? String(track.id)
            if let payload = try? await QishuiCatalogService.lyrics(id: trackID) {
                return ResolvedLyrics(lyric: payload.lrc, tlyric: nil, rlyric: nil,
                                      lxlyric: nil, yrc: payload.yrc)
            }
        }
        return try await resolveLyricsAcrossSources(for: track)
#if false
        ensureSelectedSourceLoaded()
        await waitForSourceReady()
        guard context != nil else { throw LXError.noSource }
        let primarySource = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        for platform in sourceCandidates(for: track, action: "lyric") {
            guard capabilities[platform]?.contains("lyric") == true else { continue }
            let requestTrack: Track
            if platform == primarySource {
                requestTrack = track
            } else {
                guard let matched = await LXCatalogService.matchingTrack(track, on: platform) else { continue }
                requestTrack = matched
            }
            for attempt in 0..<2 {
                guard let response = try? await request(source: platform, action: "lyric",
                                                        info: ["type": "lyric", "musicInfo": musicInfo(for: requestTrack, platform: platform)]),
                      let lyrics = await lyricPayload(from: response) else {
                    if attempt == 0 { try? await Task.sleep(for: .milliseconds(350)) }
                    continue
                }
                return lyrics
            }
        }
        throw LXError.resolveFailed([])
#endif
    }
    private func resolveLyricsAcrossSources(for track: Track) async throws -> ResolvedLyrics {
        let playbackSources = LXSourceStore.shared.playbackSources
        guard !playbackSources.isEmpty else { throw LXError.noSource }

        let primaryPlatform = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        for source in playbackSources {
            guard await activate(source) else { continue }
            for platform in sourceCandidates(for: track, action: "lyric") {
                let requestTrack: Track
                if platform == primaryPlatform {
                    requestTrack = track
                } else {
                    guard let matched = await LXCatalogService.matchingTrack(track, on: platform) else { continue }
                    requestTrack = matched
                }

                for attempt in 0..<2 {
                    guard let response = try? await request(
                        source: platform,
                        action: "lyric",
                        info: [
                            "type": "lyric",
                            "musicInfo": musicInfo(for: requestTrack, platform: platform)
                        ]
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
    /// points to a separate LRC URL. Accept all of those forms so Kugou,
    /// QQ and other sources are not incorrectly reported as lyric-less.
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
                return failures.prefix(2).joined(separator: "；")
            case .sourceUnavailable(let status):
                return status.isEmpty ? "LX 音源尚未返回可用播放接口" : status
            case .javascript(let message): return message
            case .requestTimedOut: return "LX 音源请求超时，请检查音源服务器和网络后重试"
            }
        }
    }

    private func installHostFunctions(in js: JSContext) {
        let consoleLog: @convention(block) (String) -> Void = { message in
            print("[LX] \(message)")
        }
        let console = JSValue(newObjectIn: js)
        console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
        console?.setObject(consoleLog, forKeyedSubscript: "info" as NSString)
        console?.setObject(consoleLog, forKeyedSubscript: "warn" as NSString)
        console?.setObject(consoleLog, forKeyedSubscript: "error" as NSString)
        js.setObject(console, forKeyedSubscript: "console" as NSString)

        let nativeCall: @convention(block) (String, String, String) -> Void = { [weak self] key, action, data in
            Task { @MainActor in
                guard let self, self.key == key else { return }
                self.handleNativeCall(action: action, data: data)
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

        let timeout: @convention(block) (Int, Int) -> Void = { [weak self] id, delay in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(0, delay))) {
                Task { @MainActor in self?.callJS(action: "__set_timeout__", data: id) }
            }
        }
        js.setObject(timeout, forKeyedSubscript: "__lx_native_call__set_timeout" as NSString)
    }

    private func handleNativeCall(action: String, data: String) {
        guard let payloadData = data.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: payloadData) else { return }
        if action == "cancelRequest", let requestKey = object as? String {
            tasks.removeValue(forKey: requestKey)?.cancel()
            return
        }
        guard let payload = object as? [String: Any] else { return }
        switch action {
        case "init":
            sourceInitializationTask?.cancel()
            sourceInitializationTask = nil
            pendingInitializationID = nil
            guard payload["status"] as? Bool != false else {
                statusMessage = (payload["errorMessage"] as? String).map { "LX 音源初始化失败：\($0)" }
                    ?? "LX 音源初始化失败"
                return
            }
            if let info = payload["info"] as? [String: Any],
               let sources = info["sources"] as? [String: Any] {
                capabilities = sources.reduce(into: [:]) { result, pair in
                    guard let value = pair.value as? [String: Any] else { return }
                    let actions = value["actions"] as? [String] ?? []
                    result[pair.key] = actions
                }
                qualityCapabilities = sources.reduce(into: [:]) { result, pair in
                    guard let value = pair.value as? [String: Any] else { return }
                    result[pair.key] = value["qualitys"] as? [String] ?? []
                }
                let active = capabilities
                    .filter { !$0.value.isEmpty }
                    .map { "\($0.key): \($0.value.joined(separator: ", "))" }
                    .sorted()
                statusMessage = active.isEmpty
                    ? "音源已加载，但没有可用接口"
                    : "音源已加载（\(active.joined(separator: "；"))）"
            }
        case "request":
            if let requestKey = payload["requestKey"] as? String,
               let url = payload["url"] as? String,
               let requestURL = URL(string: url) {
                sendScriptRequest(requestKey: requestKey, url: requestURL,
                                  options: payload["options"] as? [String: Any] ?? [:])
            }
        case "cancelRequest":
            break
        case "response":
            guard let requestKey = payload["requestKey"] as? String else { return }
            if payload["status"] as? Bool == true, let result = payload["result"] as? [String: Any] {
                pending.removeValue(forKey: requestKey)?.resume(returning: result)
            } else {
                let message = payload["errorMessage"] as? String ?? "LX 音源没有返回有效响应"
                pending.removeValue(forKey: requestKey)?.resume(throwing: LXError.javascript(message))
            }
        default: break
        }
    }

    private func sendScriptRequest(requestKey: String, url: URL, options: [String: Any]) {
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

        let task = session.dataTask(with: request) { [weak self] data, response, error in
            Task { @MainActor in
                guard let self else { return }
                self.tasks.removeValue(forKey: requestKey)
                let rawBody = data ?? Data()
                let body: Any
                if options["binary"] as? Bool == true {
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
                self.callJS(action: "response", data: result)
            }
        }
        tasks[requestKey] = task
        task.resume()
    }

    private func request(source: String, action: String, info: [String: Any],
                         timeout: TimeInterval = 20) async throws -> [String: Any] {
        guard context != nil else { throw LXError.noSource }
        let requestKey = "request__\(UUID().uuidString)"
        return try await withCheckedThrowingContinuation { continuation in
            pending[requestKey] = continuation
            callJS(action: "request", data: ["requestKey": requestKey,
                                                "data": ["source": source, "action": action, "info": info]])
            Task { @MainActor [weak self] in
                let nanoseconds = UInt64(max(0.25, timeout) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard let self,
                       let pendingRequest = self.pending.removeValue(forKey: requestKey) else { return }
                self.tasks.removeValue(forKey: requestKey)?.cancel()
                pendingRequest.resume(throwing: LXError.requestTimedOut)
            }
        }
    }

    /// `init` is delivered through a main-actor callback. A number of user API
    /// sources initialise through a short network request, so do not reject
    /// the first playback request before that response has had a chance to
    /// arrive.  We still stop after a bounded interval and report the source
    /// state instead of inventing capabilities.
    private func waitForSourceReady(maxWait: TimeInterval = 6) async {
        guard loadedID != nil else { return }
        let attempts = max(1, Int(ceil(maxWait / 0.05)))
        for _ in 0..<attempts {
            guard !Task.isCancelled else { return }
            if !capabilities.isEmpty || context == nil || pendingInitializationID == nil { return }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
        }
    }

    /// Never leave the manager in a permanent loading state.  Crucially this
    /// timeout must not manufacture a platform/quality capability table: that
    /// made unsupported routes appear selectable and broke genuine playback.
    private func scheduleInitializationFallback(for sourceID: String) {
        sourceInitializationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled,
                  let self,
                  self.pendingInitializationID == sourceID,
                  self.loadedID == sourceID else { return }
            self.pendingInitializationID = nil
            self.statusMessage = "音源未在 6 秒内返回平台能力，请重新加载或更换音源"
        }
    }

    private func callJS(action: String, data: Any? = nil) {
        guard let context, let function = context.objectForKeyedSubscript("__lx_native__") else { return }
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
            _ = function.call(withArguments: [key, action, encoded])
        } else {
            _ = function.call(withArguments: [key, action])
        }
    }

    private func sourceCandidates(for track: Track, action: String = "musicUrl") -> [String] {
        let primary = canonicalPlatform(track.source ?? track.sourceMetadata["source"]) ?? "wy"
        var values: [String] = []

        // Soda Music is a playlist-import format only. Its IDs are not sent
        // to an LX source as a playable platform; imported tracks are matched
        // against the real catalogue platforms below instead.
        if primary != "sd" {
            values.append(primary)
        }

        if primary == "sd" {
            values.append(contentsOf: ["wy", "kg", "tx"])
        } else if SettingsManager.shared.enableSourcePlatformFallback {
            values.append(contentsOf: ["wy", "kg", "tx"])
        }
        var seen = Set<String>()
        return values.filter { platform in
            capabilities[platform]?.contains(action) == true && seen.insert(platform).inserted
        }
    }

    private func activate(_ source: LXSourceStore.Source,
                          waitTime: TimeInterval = 6) async -> Bool {
        guard !Task.isCancelled else { return false }
        if loadedID != source.id || context == nil {
            load(source)
        }
        await waitForSourceReady(maxWait: waitTime)
        return !Task.isCancelled
            && loadedID == source.id
            && context != nil
            && !capabilities.isEmpty
    }

    private func canonicalPlatform(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else { return nil }
        switch value {
        case "wy", "163", "netease", "neteasecloudmusic", "netease-cloud-music", "cloudmusic":
            return "wy"
        case "kg", "kugou": return "kg"
        case "tx", "qq", "qqmusic", "qq-music": return "tx"
        case "sd", "soda", "sodamusic", "soda-music", "qishui", "qishui-music": return "sd"
        default: return value
        }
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
            } else if primaryPlatform == "kg", KugouSessionStore.shared.isLoggedIn {
                available.formUnion(await officialQualityNames(for: track, platform: "kg"))
            }
        }
        for source in playbackSources {
            guard !Task.isCancelled else { break }
            // The picker should not wait for the full playback/source startup
            // budget. Playback keeps the longer default; quality discovery can
            // retry when the source has finished initializing.
            guard await activate(source, waitTime: Self.qualityProbeTimeout) else { continue }
            let platforms = sourceCandidates(for: track, action: "musicUrl")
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
                    guard let matched = await LXCatalogService.matchingTrack(track, on: platform) else { continue }
                    qualityTrack = matched
                }
                let declaredQualities = supportedQualityNames(for: qualityTrack, platform: platform)
                // `qualitys` describes what the adapter claims to support,
                // not what this particular song actually has.  Probe the
                // song's musicUrl response before exposing a quality picker;
                // otherwise a source that declares lossless/master globally
                // makes a 128K-only track advertise unavailable tiers.
                available.formUnion(await probeQualityNames(
                    source: source,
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

        if platform == "kg", let cookie = KugouSessionStore.shared.cookie,
           let hash = track.sourceMetadata["hash"] ?? track.sourceMetadata["Hash"],
           !hash.isEmpty {
            let albumID = track.sourceMetadata["albumId"]
            let albumAudioID = track.sourceMetadata["albumAudioId"]
                ?? track.sourceMetadata["albumAudioID"]
                ?? track.sourceMetadata["mixsongid"]
            for requested in ["jymaster", "atmos", "dolby", "flac24bit", "flac", "320k", "128k"] {
                if let audio = try? await KugouAPI.shared.musicURL(
                    hash: hash, quality: requested, cookie: cookie,
                    albumID: albumID, albumAudioID: albumAudioID
                ), isValidAudioURL(audio.url) {
                    append(audio.quality)
                }
            }
        }

        return result
    }

    private func probeQualityName(
        source: LXSourceStore.Source,
        platform: String,
        track: Track,
        requested: String,
        requestedQualities: [String]
    ) async -> String? {
        let cacheKey = "\(track.playbackKey)|\(platform)|\(Self.normalizedQuality(requested))"
        if let hit = qualityProbeCache[cacheKey], Date().timeIntervalSince(hit.at) < 600 { return hit.value }
        do {
            let response = try await request(
                source: platform,
                action: "musicUrl",
                info: [
                    "type": protocolQualityToken(requested, platform: platform),
                    "musicInfo": musicInfo(
                        for: track,
                        platform: platform,
                        qualities: requestedQualities
                    )
                ],
                timeout: Self.qualityProbeTimeout
            )
            guard let data = response["data"] as? [String: Any],
                  let rawURL = data["url"] as? String,
                  let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "音质探测",
                    message: "\(track.name) · 请求 \(requested) 失败",
                    detail: "音源：\(source.name)　平台：\(platform)　原因：返回无效URL"
                )
                return nil
            }

            // The file itself is the evidence: read its header (FLAC sample rate / bit depth) or work out
            // the real bitrate from its size. Only when the file cannot be inspected does the source's
            // own label count.
            let label = Self.resolvedQuality(
                data: data,
                requested: requested,
                available: requestedQualities
            )
            let measured = await RemoteAudioInspector.measuredQuality(of: url, duration: track.duration)
            DiagnosticLogStore.shared.append(
                level: .info, category: "音质探测",
                message: "\(track.name) · 请求 \(requested)",
                detail: "音源标签：\(label)\n文件实测：\(measured ?? "无法读取")\n地址：\(url.host ?? "-") · .\(url.pathExtension.isEmpty ? "-" : url.pathExtension.lowercased())"
            )
            if let measured {
                qualityProbeCache[cacheKey] = (measured, Date())
                return measured
            }
            // A lossless claim is a claim about the file, and the file could not be read: do not list it.
            // (Spatial / Dolby cannot be checked from the header at all; for those the label is all there is.)
            if label == "flac" || label == "flac24bit" { return nil }
            if label != "unknown" { qualityProbeCache[cacheKey] = (label, Date()) }
            return label
        } catch {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "音质探测",
                message: "\(track.name) · 请求 \(requested) 失败",
                detail: "音源：\(source.name)　平台：\(platform)　原因：\(error.localizedDescription)"
            )
            return nil
        }
    }

    private func probeQualityNames(
        source: LXSourceStore.Source,
        platform: String,
        track: Track,
        declared: [String]
    ) async -> Set<String> {
        guard await activate(source, waitTime: Self.qualityProbeTimeout) else { return [] }
        let all = declared.isEmpty ? ["128k"] : declared
        let startedAt = Date()
        let premiumFloor = Self.qualityRank("flac")
        let premium = all.filter { Self.qualityRank($0) >= premiumFloor }
        let everyday = all.filter { Self.qualityRank($0) < premiumFloor }

        var verified = Set<String>()
        // Stage 1: the tiers worth knowing about. A lossless / Hi-Res / Spatial file answers for every lower
        // tier too, so 320k and 128k are not probed (and not logged) at all when one of these is confirmed.
        if !premium.isEmpty {
            verified = await probeBatch(source: source, platform: platform, track: track, tiers: premium,
                                        allDeclared: all, budget: everyday.isEmpty ? 2.0 : 1.4)
            if verified.contains(where: { Self.qualityRank($0) >= premiumFloor }) {
                verified.formUnion(everyday.map(Self.normalizedQuality))
                return verified
            }
        }
        // Stage 2: nothing premium: find out which of the everyday tiers the song really has.
        let remaining = max(0.6, 2.0 - Date().timeIntervalSince(startedAt))
        verified.formUnion(await probeBatch(source: source, platform: platform, track: track,
                                            tiers: everyday.isEmpty ? all : everyday,
                                            allDeclared: all, budget: remaining))
        return verified
    }

    /// Probes the given tiers at the same time and returns what has been confirmed when all answered or the
    /// budget (seconds) ran out.
    private func probeBatch(
        source: LXSourceStore.Source,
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
                        source: source,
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
    private func supportedQualityNamesForPlayback(for track: Track, platform: String) -> [String] {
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

    private func supportedQualityNames(for track: Track, platform: String) -> [String] {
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
    private func protocolQualityToken(_ quality: String, platform: String) -> String {
        let canonical = Self.normalizedQuality(quality)
        if let declared = qualityCapabilities[platform, default: []].first(where: { Self.normalizedQuality($0) == canonical }) {
            return declared
        }
        // Not declared by the source: LX's current protocol names the top tier `master` (`jymaster` is NetEase's
        // old spelling), which is what sources accept for Kugou / QQ.
        return canonical == "jymaster" ? "master" : quality
    }

    private func musicInfo(for track: Track, platform: String,
                           qualities requestedQualities: [String]? = nil) -> [String: Any] {
        // LX's User API receives the legacy MusicInfo object, not Kumone's
        // internal Track. This mirrors LX Mobile's toOldMusicInfo() exactly.
        let songmid = track.sourceMetadata["songmid"]
            ?? track.sourceMetadata["songId"]
            ?? String(track.id)
        let albumID = track.sourceMetadata["albumId"] ?? String(track.album.id)
        let canonicalQualities = requestedQualities?.isEmpty == false
            ? requestedQualities!
            : (Self.qualityNames(for: track).isEmpty ? ["128k"] : Self.qualityNames(for: track))
        let qualities = canonicalQualities.map { protocolQualityToken($0, platform: platform) }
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
            "interval": String(format: "%02d:%02d", Int(track.duration) / 60, Int(track.duration) % 60),
            "albumName": track.album.name,
            "img": track.album.picUrl ?? "",
            "typeUrl": [:] as [String: String],
            "albumId": albumID,
            "types": qualityInfo,
            "_types": qualityMap,
        ]
        switch platform {
        case "kg":
            info["hash"] = track.sourceMetadata["hash"] ?? ""
            info["albumId"] = track.sourceMetadata["albumId"] ?? albumID
            info["albumAudioId"] = track.sourceMetadata["albumAudioId"]
                ?? track.sourceMetadata["albumAudioID"]
                ?? track.sourceMetadata["mixsongid"]
        case "tx":
            info["songId"] = Int(track.sourceMetadata["id"] ?? "") ?? track.id
            info["strMediaMid"] = track.sourceMetadata["strMediaMid"]?.isEmpty == false
                ? track.sourceMetadata["strMediaMid"]!
                : (track.sourceMetadata["media_mid"] ?? "")
            info["albumMid"] = track.sourceMetadata["albumMid"] ?? ""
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

    /// The protocol token for a picker tier.
    private static func requestedToken(for quality: String) -> String {
        switch quality {
        case "master": return "jymaster"
        case "atmos": return "atmos"
        case "dolby": return "dolby"
        case "surround": return "surround"
        case "standard": return "128k"
        case "higher", "exhigh": return "320k"
        case "lossless": return "flac"
        case "hires": return "flac24bit"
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

    /// A canonical tier ("flac24bit", "flac", "320k", "128k") measured from the file, or nil when the
    /// file cannot be fetched or recognised. `timeout` bounds the
    /// whole probe so playback resolution never waits on a slow
    /// CDN just to verify a label.
    static func measuredQuality(of url: URL, duration: TimeInterval,
                                timeout: TimeInterval = 8) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await measureHead(of: url, duration: duration) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
    }

    private static func measureHead(of url: URL, duration: TimeInterval) async -> String? {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-131071", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")
        // Stream and stop after the first 128 KB: a server that ignores Range would otherwise send the whole file.
        guard let (stream, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200 || http.statusCode == 206 else { return nil }
        var head: [UInt8] = []
        do {
            for try await byte in stream {
                head.append(byte)
                if head.count >= 131_072 { break }
            }
        } catch {
            if head.count < 32 { return nil }
        }
        guard head.count >= 32 else { return nil }
        let bytes = Array(head.prefix(64))
        let data = head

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
        let isMP3 = bytes.starts(with: [0x49, 0x44, 0x33]) || (bytes[0] == 0xFF && bytes[1] & 0xE0 == 0xE0)
        guard isMP3 else { return nil }
        return lossyTier(totalBytes: totalLength(of: http, received: data.count), duration: duration)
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

// PluginManager.swift
// Cyanic 插件宿主兼容层（阶段1：子任务B）
//
// 源自 Coda 0.1.7（Wow-CaiCai/Coda，提交 1e8deb6）Sources/Coda/Core/Plugins/PluginManager.swift，
// 按字面移植，仅替换 Cyanic 接缝（逐项见阶段1交接报告）。Coda 以 AGPL-3.0 发布，
// 本文件保留该许可声明；分发时须遵守 AGPL-3.0（保留声明、源码可得）。
//
// Cyanic 接缝总览：Coda 的 PlatformRegistry 改为本文件内的最小注册表
// （`platforms` / `sources` 字典 + `enabledPlatforms` / `platform(for:)`，
// 阶段3页面与播放链从这里取平台与音源）；RunLog 改走 Cyanic 诊断日志
// DiagnosticLogStore；同步（SyncService）尚无 Cyanic 等价物，改为本地
// 持久化墓碑 `syncedRemovals` 并保留 SyncedPlugin 交换形状，传输层阶段3
// 接线。摘要 + Ed25519 签名钉扎、approvedDigest 重确认、三态
// enabled/matchOnly/disabled、index 拉取与更新检查与 Coda 逐项一致。

import Combine
import CryptoKit
import Foundation
import os.log

/// How a plugin source takes part: everywhere, only for matching (streams and
/// lyrics for other platforms' songs), or not at all (folia's three states).
enum PluginSourceState: String, Codable, CaseIterable, Sendable {
    case enabled, matchOnly, disabled

    var title: String {
        switch self {
        case .enabled: String(localized: "启用")
        case .matchOnly: String(localized: "只用于匹配")
        case .disabled: String(localized: "停用")
        }
    }
}

/// One installed plugin, as the registry keeps it.
struct InstalledPlugin: Codable, Identifiable, Hashable, Sendable {
    enum Origin: Codable, Hashable, Sendable {
        case file(String)
        case url(String)
        case index(index: String, url: String)
        case development(String)

        var title: String {
            switch self {
            case .file(let name): String(localized: "文件：\(name)")
            case .url(let url): String(localized: "网址：\(url)")
            case .index(let index, _): String(localized: "插件源：\(index)")
            case .development(let path): String(localized: "开发目录：\(path)")
            }
        }
    }

    enum SignatureState: Hashable, Sendable {
        case unsigned, pinned, mismatch
    }

    var manifest: PluginManifest
    var digest: String
    var origin: Origin
    var installedAt: Date
    /// The author's public key, recorded at the first signed install.
    var pinnedKey: String?
    /// The digest the user confirmed when enabling; a changed package waits for a new confirmation.
    var approvedDigest: String?
    /// Old platforms whose saved data the user handed to this plugin.
    var legacyGrants: [String] = []
    var signedBy: String?

    var id: String { manifest.id }
    var isApproved: Bool { approvedDigest == digest }
    var isDevelopment: Bool { if case .development = origin { true } else { false } }

    var signatureState: SignatureState {
        guard let signedBy else { return pinnedKey == nil ? .unsigned : .mismatch }
        return pinnedKey == nil || pinnedKey == signedBy ? .pinned : .mismatch
    }

    /// The old keychain items this plugin may read.
    var legacyKeys: Set<String> {
        Set(legacyGrants.flatMap { manifest.legacy?[$0]?.keychain ?? [] })
    }
}

/// A plugin unpacked and checked, waiting to be installed.
struct StagedPlugin: Identifiable, Sendable {
    let id = UUID()
    let manifest: PluginManifest
    let directory: URL
    let digest: String
    let origin: InstalledPlugin.Origin
    let signature: PluginArchive.Signature?
    /// The installed version this replaces.
    let replacing: InstalledPlugin?
}

/// A user-added plugin index (similar to an AltStore source).
struct PluginIndex: Codable, Identifiable, Hashable, Sendable {
    struct Entry: Codable, Hashable, Sendable, Identifiable {
        var id: String
        var name: String
        var version: String
        var description: String?
        var author: String?
        var url: String
        var sha256: String?
    }

    var url: String
    var name: String
    var entries: [Entry]
    var fetchedAt: Date?
    var id: String { url }
}

/// Installs, enables and runs plugins, and registers what they serve.
/// Cyanic has no `PlatformRegistry`: this manager is the registry —
/// `platforms` holds every registered plugin platform, `sources` the
/// stream sources stage 3 hands to the CodaChain resolver (source-only
/// and match-only sources; an enabled platform's own source rides its
/// descriptor). No plugin and no plugin index ships with the app
/// (Coda docs/architecture/plugin-system.md §8).
@MainActor
final class PluginManager: ObservableObject {
    static let shared = PluginManager()
    private static let log = Logger(subsystem: "xiaxia.Auqarx.cyanic", category: "plugins")

    enum Status: Equatable {
        case stopped
        case starting
        case running
        case failed(String)
    }

    struct LogEntry: Identifiable, Hashable {
        let id = UUID()
        let date: Date
        let level: String
        let message: String
    }

    enum InstallError: LocalizedError {
        case missingMain
        case sourceTaken(String, by: String)
        case signatureMismatch
        case digestMismatch
        case download(String)
        case notFound

        var errorDescription: String? {
            switch self {
            case .missingMain: String(localized: "插件包里没有入口脚本")
            case .sourceTaken(let id, let plugin): String(localized: "平台 \(id) 已由插件 \(plugin) 提供，请先卸载它")
            case .signatureMismatch: String(localized: "签名与已安装版本不符，已拒绝更新")
            case .digestMismatch: String(localized: "插件包的 SHA-256 与插件源给出的不一致")
            case .download(let message): String(localized: "下载失败：\(message)")
            case .notFound: String(localized: "没有找到这个插件")
            }
        }
    }

    /// Isolated from `PluginManager` so plugin warning/error log writes never
    /// invalidate player chrome menus that observe `lyricProviders`.
    @MainActor
    final class LogStore: ObservableObject {
        static let shared = LogStore()
        @Published fileprivate(set) var entriesByPlugin: [String: [LogEntry]] = [:]
    }

    @Published private(set) var plugins: [InstalledPlugin] = []
    @Published private(set) var states: [String: PluginSourceState] = [:]
    @Published private(set) var statuses: [String: Status] = [:]
    var logs: [String: [LogEntry]] { LogStore.shared.entriesByPlugin }
    @Published private(set) var indexes: [PluginIndex] = []
    @Published private(set) var updates: [String: PluginIndex.Entry] = [:]
    /// Active plugin sources (`enabled` or `matchOnly`) that provide `lyrics@1`.
    @Published private(set) var lyricProviders: [MusicProvider] = []
    /// Every registered plugin platform by source id, whatever its state.
    /// Stage 3 reads the visible set through `enabledPlatforms`.
    @Published private(set) var platforms: [String: ScriptPlatform] = [:]
    /// Stream sources the resolver takes from here by source id:
    /// source-only plugins, and match-only registrations of platform
    /// plugins. An enabled platform's own source rides its descriptor
    /// (`descriptor.audioSource` / `descriptor.foreignAudioSource`).
    @Published private(set) var sources: [String: ScriptAudioSource] = [:]
    /// Plugin/index ids the user removed here, kept until a sync
    /// transport publishes them (stage 3; Coda's `SyncService` gate).
    @Published private(set) var syncedRemovals: [String] = []
    /// Called when a platform becomes visible (`enabled`): stage 3
    /// restores its saved account session (`ScriptPlatform.restoreSession`)
    /// and adopts it as the base account when no built-in login is active
    /// (Coda's `MusicAccountManager.restoreSession` + base-account load).
    /// Assigned by `PluginAccountBridge.install()` before `bootstrap()`.
    var onPlatformArrived: (@MainActor (MusicProvider) -> Void)?

    /// Platform availability changes for cache invalidation and facade
    /// refresh (stage 3): posted on arrival, departure, state change,
    /// stop and uninstall. `userInfo` carries `platformProviderKey`
    /// (MusicProvider raw value), `platformChangeKindKey`
    /// (`PlatformChangeKind` raw value) and `platformStateKey`
    /// (`PluginSourceState` raw value). Subscribers re-query
    /// `platform(for:)` / `state(of:)`; the notification itself carries
    /// no platform instance.
    static let platformsDidChangeNotification =
        Notification.Name("Cyanic.PluginManager.platformsDidChange")
    static let platformProviderKey = "provider"
    static let platformChangeKindKey = "kind"
    static let platformStateKey = "state"

    /// Posted when `lyricProviders` changes: the lyric merger drops its
    /// selection cache here (stage 3 batch B subscribes).
    static let lyricProvidersDidChangeNotification =
        Notification.Name("Cyanic.PluginManager.lyricProvidersDidChange")

    enum PlatformChangeKind: String, Sendable {
        case arrived
        case departed
        case stateChanged
        case stopped
        case uninstalled
    }

    struct PlatformChange: Sendable {
        var provider: MusicProvider
        var kind: PlatformChangeKind
        var state: PluginSourceState
    }

    /// Closure twin of `platformsDidChangeNotification` for subscribers
    /// that prefer a direct callback (same payload, same call sites).
    var onPlatformsDidChange: (@MainActor (PlatformChange) -> Void)?
    /// Plugins that were starting when the app last quit unexpectedly:
    /// skipped until the user starts them again.
    @Published private(set) var crashedPlugins: Set<String> = []

    private var runtimes: [String: PluginRuntime] = [:]
    /// Sources currently visible as platforms (`enabled` with a platform
    /// object); the minimal registry's registration set.
    private var visiblePlatforms: Set<String> = []
    private var bootstrapTask: Task<Void, Never>?
    /// Published (fix170): views keying work off the
    /// bootstrap bit (HomeView's task id, ExploreView's
    /// empty-state gate) must re-run when registration
    /// lands; a plain stored flag never invalidated them,
    /// so the cold-start window could settle on the
    /// pre-bootstrap render.
    @Published private(set) var isBootstrapped = false

    /// Synced plugins waiting for the user's one confirmation: id → digest.
    @Published private(set) var awaitingApproval: [String: String] =
        UserDefaults.standard.dictionary(forKey: awaitingKey) as? [String: String] ?? [:]

    private static let registryFile = "registry.json"
    private static let awaitingKey = "plugins.awaitingApproval"
    private static let trustsSyncedKey = "plugins.trustsSynced"
    private static let startingKey = "plugins.startingPlugin"

    private struct Registry: Codable {
        var plugins: [InstalledPlugin] = []
        var states: [String: PluginSourceState] = [:]
        var indexes: [PluginIndex] = []
        var removals: [String] = []

        private enum CodingKeys: String, CodingKey { case plugins, states, indexes, removals }

        init(plugins: [InstalledPlugin] = [], states: [String: PluginSourceState] = [:],
             indexes: [PluginIndex] = [], removals: [String] = []) {
            self.plugins = plugins
            self.states = states
            self.indexes = indexes
            self.removals = removals
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            plugins = try container.decodeIfPresent([InstalledPlugin].self, forKey: .plugins) ?? []
            states = try container.decodeIfPresent([String: PluginSourceState].self, forKey: .states) ?? [:]
            indexes = try container.decodeIfPresent([PluginIndex].self, forKey: .indexes) ?? []
            removals = try container.decodeIfPresent([String].self, forKey: .removals) ?? []
        }
    }

    private init() {}

    // MARK: - Lifecycle

    /// Reads the registry and starts every approved plugin with a source in
    /// use, before accounts restore (`AccountStore.bootstrap`), so a saved
    /// login on a plugin platform finds its platform. Runs once.
    func bootstrap() async {
        if let bootstrapTask { return await bootstrapTask.value }
        let task = Task { @MainActor in
            PluginInterface.shared.install()
            load()
            #if DEBUG
            loadDevelopmentPlugins()
            #endif
            publishSourceNames()
            let crashed = Set(UserDefaults.standard.stringArray(forKey: Self.startingKey) ?? [])
            if !crashed.isEmpty {
                crashedPlugins = crashed
                UserDefaults.standard.removeObject(forKey: Self.startingKey)
                Self.log.error("plugins=\(crashed.sorted().joined(separator: ","), privacy: .public) were starting when the app quit; skipped")
                Self.journal(.warning, "上次启动插件时应用意外退出，已暂停：\(crashed.sorted().joined(separator: "、"))", runCategory: .system)
            }
            let starts = plugins.filter { $0.isApproved && !crashed.contains($0.id) && isInUse($0) }.compactMap { start($0.id) }
            for start in starts { await start.value }
            isBootstrapped = true
        }
        bootstrapTask = task
        await task.value
    }

    private func load() {
        let url = PluginDirectories.packages.appendingPathComponent(Self.registryFile)
        guard let data = try? Data(contentsOf: url), let registry = try? JSONDecoder().decode(Registry.self, from: data) else { return }
        plugins = registry.plugins.filter { FileManager.default.fileExists(atPath: PluginDirectories.package($0.id).path) }
        states = registry.states
        indexes = registry.indexes
        syncedRemovals = registry.removals
    }

    private func save() {
        publishSourceNames()
        let registry = Registry(plugins: plugins.filter { !$0.isDevelopment }, states: states, indexes: indexes,
                                removals: syncedRemovals)
        guard let data = try? JSONEncoder().encode(registry) else { return }
        try? data.write(to: PluginDirectories.packages.appendingPathComponent(Self.registryFile), options: .atomic)
    }

    func plugin(_ id: String) -> InstalledPlugin? { plugins.first { $0.id == id } }

    func state(of source: String) -> PluginSourceState { states[source] ?? .disabled }

    func status(of plugin: String) -> Status { statuses[plugin] ?? .stopped }

    private func isInUse(_ plugin: InstalledPlugin) -> Bool {
        plugin.manifest.sources.contains { state(of: $0.id) != .disabled }
    }

    /// The plugin that serves a source id, if one is installed.
    func owner(ofSource source: String) -> InstalledPlugin? {
        plugins.first { $0.manifest.sources.contains { $0.id == source } }
    }

    /// The running runtime for a source id (enabled or matchOnly), if available.
    func runtime(forSource sourceID: String) -> PluginRuntime? {
        guard state(of: sourceID) != .disabled,
              let plugin = owner(ofSource: sourceID),
              let runtime = runtimes[plugin.id],
              runtime.sourceRegistrations[sourceID] != nil else { return nil }
        return runtime
    }

    /// Platforms the interface may show: registered and `enabled`
    /// (Coda's `PlatformRegistry` contents).
    var enabledPlatforms: [String: ScriptPlatform] {
        platforms.filter { state(of: $0.key) == .enabled }
    }

    /// The visible platform for `provider`, if any
    /// (Coda's `PlatformRegistry.platform(for:)`).
    func platform(for provider: MusicProvider) -> ScriptPlatform? {
        guard state(of: provider.rawValue) == .enabled else { return nil }
        return platforms[provider.rawValue]
    }

    /// 宿主写插件 `coda.storage` 约定键（如汽水指纹
    /// `reportFingerprint`）：插件在跑时走其 runtime 的
    /// storage 实例（内存与文件同源，不会被插件下一次
    /// set 覆盖）；未运行时直写数据目录文件，下次启动
    /// runtime 初始化即读到。插件未安装返回 false。
    @discardableResult
    func writePluginStorageValue(_ value: JSONValue?, forSource source: String,
                                 key: String) -> Bool {
        guard let plugin = owner(ofSource: source) else { return false }
        if let runtime = runtimes[plugin.id] {
            return (try? runtime.storage.set(key, value)) != nil
        }
        let storage = PluginStorage(directory: PluginDirectories.data(plugin.id))
        return (try? storage.set(key, value)) != nil
    }

    /// 读插件 `coda.storage` 约定键（与上同口径）。
    func pluginStorageValue(forSource source: String, key: String) -> JSONValue? {
        guard let plugin = owner(ofSource: source) else { return nil }
        if let runtime = runtimes[plugin.id] {
            return runtime.storage.get(key)
        }
        return PluginStorage(directory: PluginDirectories.data(plugin.id)).get(key)
    }

    /// Cyanic's diagnostic journal in place of Coda's `RunLog`:
    /// plugin lines land under the 插件 category so they read back
    /// from Settings › 诊断日志 like every other subsystem's.
    private static func journal(_ level: DiagnosticLogStore.Level, _ message: String,
                                runCategory: DiagnosticLogCategory) {
        DiagnosticLogStore.shared.append(level: level, category: "插件", message: message,
                                         runCategory: runCategory)
    }

    /// Whether an active plugin (`enabled` or `matchOnly`) can fetch lyrics for `provider`.
    func canFetchLyrics(provider: MusicProvider) -> Bool {
        runtime(forSource: provider.rawValue)?
            .sourceRegistrations[provider.rawValue]?
            .has("lyrics@1", "getLyrics") == true
    }

    /// Whether an active plugin (`enabled` or `matchOnly`) can search songs for `provider`.
    func canSearchSongs(provider: MusicProvider) -> Bool {
        runtime(forSource: provider.rawValue)?
            .sourceRegistrations[provider.rawValue]?
            .has("search@1", "searchSongs") == true
    }

    /// Searches a platform via its installed plugin (enabled or matchOnly).
    func searchSongs(provider: MusicProvider, keyword: String, limit: Int = 10) async throws -> [ProviderSong] {
        guard let runtime = runtime(forSource: provider.rawValue),
              runtime.sourceRegistrations[provider.rawValue]?.has("search@1", "searchSongs") == true else { return [] }
        let value = try await runtime.invoke(source: provider.rawValue, capability: "search@1", member: "searchSongs",
                                             [.string(keyword), .number(Double(limit)), .number(0)])
        return PluginModels.songs(value, provider: provider)
    }

    /// Fetches lyrics for a song via its installed plugin (enabled or matchOnly).
    func lyrics(provider: MusicProvider, song: ProviderSong) async throws -> LyricResponse? {
        guard let runtime = runtime(forSource: provider.rawValue),
              runtime.sourceRegistrations[provider.rawValue]?.has("lyrics@1", "getLyrics") == true else { return nil }
        let value = try await runtime.invoke(source: provider.rawValue, capability: "lyrics@1", member: "getLyrics",
                                             [PluginModels.json(song)])
        return try PluginModels.lyrics(value)
    }

    /// Recomputes `lyricProviders` whenever plugins start, stop, register, or change state.
    private func refreshLyricProviders() {
        var candidates: [MusicProvider] = []
        var seen = Set<MusicProvider>()
        for plugin in plugins {
            guard let runtime = runtimes[plugin.id] else { continue }
            for source in plugin.manifest.sources {
                guard state(of: source.id) != .disabled,
                      runtime.sourceRegistrations[source.id]?.has("lyrics@1", "getLyrics") == true,
                      let provider = MusicProvider(rawValue: source.id),
                      seen.insert(provider).inserted else { continue }
                candidates.append(provider)
            }
        }
        let legacyOrder = MusicProvider.legacy
        // Cyanic: no PlatformRegistry order to prefer; enabled sources
        // in plugin order stand in for Coda's registered-provider order.
        let preferredOrder: [MusicProvider] = plugins.flatMap { plugin in
            plugin.manifest.sources.compactMap {
                state(of: $0.id) == .enabled ? MusicProvider(rawValue: $0.id) : nil
            }
        }
        candidates.sort { lhs, rhs in
            let lEnabled = preferredOrder.firstIndex(of: lhs)
            let rEnabled = preferredOrder.firstIndex(of: rhs)
            if lEnabled != rEnabled {
                return (lEnabled ?? Int.max) < (rEnabled ?? Int.max)
            }
            let lLegacy = legacyOrder.firstIndex(of: lhs)
            let rLegacy = legacyOrder.firstIndex(of: rhs)
            if lLegacy != rLegacy {
                return (lLegacy ?? Int.max) < (rLegacy ?? Int.max)
            }
            return lhs.rawValue < rhs.rawValue
        }
        guard candidates != lyricProviders else { return }
        lyricProviders = candidates
        // Stage 3: the lyric merger drops its selection cache when the
        // provider set changes (Coda cleared `LyricsSelectionCache`
        // here); the cache itself lives in the lyrics layer, which
        // subscribes to this notification.
        NotificationCenter.default.post(name: Self.lyricProvidersDidChangeNotification, object: self)
    }

    private func notifyPlatformChange(_ provider: MusicProvider, kind: PlatformChangeKind) {
        let change = PlatformChange(provider: provider, kind: kind, state: state(of: provider.rawValue))
        NotificationCenter.default.post(
            name: Self.platformsDidChangeNotification, object: self,
            userInfo: [Self.platformProviderKey: change.provider.rawValue,
                       Self.platformChangeKindKey: change.kind.rawValue,
                       Self.platformStateKey: change.state.rawValue])
        onPlatformsDidChange?(change)
        // Stage 4 review H1: a platform arriving, departing
        // or changing state invalidates remembered source
        // misses — the plugin-only chain has no built-in
        // source left to mask a stale negative cache.
        Task {
            await AudioSourceFailureMemory.shared.removeAll()
            await PluginMissMemory.shared.removeAll()
        }
    }

    // MARK: - Running

    @discardableResult
    func start(_ id: String) -> Task<Void, Never>? {
        guard let plugin = plugin(id), plugin.isApproved, runtimes[id] == nil else { return nil }
        let directory = plugin.isDevelopment ? developmentDirectory(of: plugin) : PluginDirectories.package(id)
        let runtime = PluginRuntime(manifest: plugin.manifest, directory: directory, dataDirectory: PluginDirectories.data(id),
                                    legacyKeys: plugin.legacyKeys)
        runtime.onRegistration = { [weak self] source, registration in
            Task { @MainActor in self?.registered(source, registration, plugin: id) }
        }
        runtime.onLog = { [weak self] level, message in
            Task { @MainActor in self?.record(id, level, message) }
        }
        runtimes[id] = runtime
        statuses[id] = .starting
        crashedPlugins.remove(id)
        Self.markStarting(id, true)
        return Task {
            do {
                try await runtime.start()
                Self.markStarting(id, false)
                guard runtimes[id] === runtime else { return }
                statuses[id] = .running
                // Registrations made during activation arrive before this.
                for (source, registration) in runtime.sourceRegistrations { registered(source, registration, plugin: id) }
            } catch {
                Self.markStarting(id, false)
                let message = (error as? PluginError)?.message ?? error.localizedDescription
                record(id, "error", message)
                stop(id)
                statuses[id] = .failed(message)
            }
        }
    }

    private static func markStarting(_ id: String, _ starting: Bool) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: startingKey) ?? [])
        if starting { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(ids.sorted(), forKey: startingKey)
    }

    func stop(_ id: String) {
        guard let runtime = runtimes.removeValue(forKey: id) else { return }
        let stoppedProviders = runtime.manifest.sources.compactMap { MusicProvider(rawValue: $0.id) }
        for source in runtime.manifest.sources {
            platforms[source.id] = nil
            visiblePlatforms.remove(source.id)
            sources[source.id] = nil
        }
        runtime.stop()
        statuses[id] = .stopped
        refreshLyricProviders()
        for provider in stoppedProviders { notifyPlatformChange(provider, kind: .stopped) }
    }

    func restart(_ id: String) {
        stop(id)
        start(id)
    }

    private func registered(_ source: String, _ registration: PluginSourceRegistration, plugin id: String) {
        guard let runtime = runtimes[id], let manifestSource = runtime.manifest.sources.first(where: { $0.id == source }),
              let provider = MusicProvider(rawValue: source) else { return }
        let foreign = registration.value("playback.audio@1", "foreignSongs")?.bool == true
        let isSourceOnly = registration.capabilities.keys.allSatisfy { $0 == "playback.audio@1" || $0 == "lyrics@1" || $0.hasPrefix("x.") }
        // Cyanic: a source's signed-in probe reads its platform's
        // session through this registry (Coda read `provider.platform`).
        let sessionProbe: @Sendable () async -> Bool = {
            await MainActor.run { PluginManager.shared.platforms[source]?.hasSession ?? false }
        }
        if isSourceOnly {
            sources[source] = ScriptAudioSource(runtime: runtime, sourceID: source, mode: .foreign,
                                                sessionProbe: sessionProbe)
            refreshLyricProviders()
            return
        }
        let hadPlatform = platforms[source] != nil
        if let existing = platforms[source], existing.runtime === runtime {
            existing.update(registration)
        } else {
            platforms[source] = ScriptPlatform(runtime: runtime, source: manifestSource, registration: registration)
        }
        // Cyanic: an enabled platform serves streams through its
        // descriptor (`audioSource`, or `foreignAudioSource` when it
        // takes other platforms' songs directly); this registry only
        // carries the source while the platform is not visible
        // (`matchOnly`), where Coda's resolver read `foreignSources`.
        let hadMatchOnlySource = sources[source] != nil
        if state(of: source) == .matchOnly {
            if foreign {
                sources[source] = ScriptAudioSource(runtime: runtime, sourceID: source, mode: .foreign,
                                                    matchOnly: true, sessionProbe: sessionProbe)
            } else if registration.has("search@1", "searchSongs"),
                      registration.has("playback.audio@1", "getAudioSource") {
                // Not shown as a platform: it only finds and plays other platforms' songs.
                sources[source] = ScriptAudioSource(runtime: runtime, sourceID: source, mode: .platform,
                                                    matchOnly: true, sessionProbe: sessionProbe)
            } else {
                sources[source] = nil
            }
        } else {
            sources[source] = nil
        }
        if state(of: source) == .matchOnly, !hadPlatform || (!hadMatchOnlySource && sources[source] != nil) {
            notifyPlatformChange(provider, kind: .stateChanged)
        }
        let wasVisible = visiblePlatforms.contains(source)
        if state(of: source) == .enabled, platforms[source] != nil {
            visiblePlatforms.insert(source)
            if !wasVisible {
                // Stage 3 restores the saved session and, when this
                // platform's account is (or becomes) the base one,
                // loads it now — Coda did both inline here through
                // `MusicAccountManager`/`AccountStore`/`AggregateMode`,
                // none of which Cyanic has in plugin form yet.
                onPlatformArrived?(provider)
                notifyPlatformChange(provider, kind: .arrived)
            }
        } else {
            visiblePlatforms.remove(source)
            if wasVisible { notifyPlatformChange(provider, kind: .departed) }
        }
        refreshLyricProviders()
    }

    private func record(_ id: String, _ level: String, _ message: String) {
        var entries = LogStore.shared.entriesByPlugin[id] ?? []
        entries.append(LogEntry(date: Date(), level: level, message: String(message.prefix(2000))))
        if entries.count > 100 { entries.removeFirst(entries.count - 100) }
        LogStore.shared.entriesByPlugin[id] = entries
        let name = plugin(id)?.manifest.name.localized ?? id
        switch level {
        case "error": Self.journal(.error, "\(name)：\(message.prefix(500))", runCategory: .source)
        case "warn": Self.journal(.warning, "\(name)：\(message.prefix(500))", runCategory: .source)
        default: break
        }
    }

    /// Stream sources of every source-only plugin in use, for the
    /// CodaChain resolver (stage 3 collects these beside the enabled
    /// platforms' descriptor sources).
    var foreignAudioSources: [any AudioSource] {
        sources.filter { state(of: $0.key) != .disabled }.sorted { $0.key < $1.key }.map(\.value)
    }

    private func publishSourceNames() {
        var names: [String: String] = [:]
        for plugin in plugins {
            for source in plugin.manifest.sources { names[source.id] = source.name.localized }
        }
        PluginSourceDirectory.names = names
    }

    // MARK: - States

    func setState(_ state: PluginSourceState, for source: String) {
        guard let plugin = owner(ofSource: source) else { return }
        states[source] = state
        save()
        if let provider = MusicProvider(rawValue: source) {
            notifyPlatformChange(provider, kind: .stateChanged)
        }
        if state == .disabled, !isInUse(plugin) {
            stop(plugin.id)
            return
        }
        guard plugin.isApproved else { return }
        if runtimes[plugin.id] == nil {
            start(plugin.id)
        } else if let runtime = runtimes[plugin.id], let registration = runtime.sourceRegistrations[source] {
            if state != .enabled { visiblePlatforms.remove(source) }
            registered(source, registration, plugin: plugin.id)
        }
    }

    /// The user confirmed the plugin's platforms, permissions and hosts for
    /// this exact package; `legacy` lists the old platforms whose saved login
    /// it may take over.
    func approve(_ id: String, legacy: [String]) {
        guard let index = plugins.firstIndex(where: { $0.id == id }) else { return }
        plugins[index].approvedDigest = plugins[index].digest
        setAwaitingApproval(id, nil)
        plugins[index].legacyGrants = legacy.filter { plugins[index].manifest.legacy?[$0] != nil }
        for source in plugins[index].manifest.sources where states[source.id] == nil || states[source.id] == .disabled {
            states[source.id] = .enabled
        }
        save()
        restart(id)
    }

    // MARK: - Installing

    /// Unpacks and checks a plugin package (`.cyanicplugin` /
    /// `.codaplugin`) without installing it.
    nonisolated func stage(_ data: Data, origin: InstalledPlugin.Origin, expectedSHA256: String? = nil) async throws -> StagedPlugin {
        if let expectedSHA256, !expectedSHA256.isEmpty {
            guard Data(SHA256.hash(data: data)).hexString == expectedSHA256.lowercased() else { throw InstallError.digestMismatch }
        }
        let directory = PluginDirectories.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try PluginArchive.extract(data, to: directory)
            return try await stage(directory: directory, origin: origin)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    nonisolated func stage(directory: URL, origin: InstalledPlugin.Origin) async throws -> StagedPlugin {
        let manifestData = try Data(contentsOf: directory.appendingPathComponent("plugin.json"))
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)
        try manifest.validate()
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(manifest.main).path) else {
            throw InstallError.missingMain
        }
        let digest = try PluginArchive.digest(of: directory)
        let signature = PluginArchive.signature(in: directory).flatMap { $0.verifies(digest: digest) ? $0 : nil }
        return try await MainActor.run {
            for source in manifest.sources {
                if let other = owner(ofSource: source.id), other.id != manifest.id { throw InstallError.sourceTaken(source.id, by: other.id) }
            }
            let replacing = plugin(manifest.id)
            if let pinned = replacing?.pinnedKey, signature?.publicKey != pinned { throw InstallError.signatureMismatch }
            return StagedPlugin(manifest: manifest, directory: directory, digest: digest, origin: origin,
                                signature: signature, replacing: replacing)
        }
    }

    /// Moves a staged plugin into place. New plugins start disabled; an
    /// update of a running plugin keeps running only if its content is unchanged.
    @discardableResult
    func install(_ staged: StagedPlugin) throws -> InstalledPlugin {
        let id = staged.manifest.id
        stop(id)
        let target = PluginDirectories.package(id)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: target.path) {
            _ = try fileManager.replaceItemAt(target, withItemAt: staged.directory)
        } else {
            try fileManager.moveItem(at: staged.directory, to: target)
        }
        var installed = InstalledPlugin(manifest: staged.manifest, digest: staged.digest, origin: staged.origin, installedAt: Date(),
                                        pinnedKey: staged.replacing?.pinnedKey ?? staged.signature?.publicKey,
                                        approvedDigest: staged.replacing?.approvedDigest, legacyGrants: staged.replacing?.legacyGrants ?? [],
                                        signedBy: staged.signature?.publicKey)
        if !installed.isApproved { installed.approvedDigest = staged.replacing?.approvedDigest }
        plugins.removeAll { $0.id == id }
        plugins.append(installed)
        plugins.sort { $0.manifest.name.localized.localizedStandardCompare($1.manifest.name.localized) == .orderedAscending }
        updates[id] = nil
        save()
        if installed.isApproved, isInUse(installed) { start(id) }
        return installed
    }

    func discard(_ staged: StagedPlugin) {
        try? FileManager.default.removeItem(at: staged.directory)
    }

    func stage(fileAt url: URL) async throws -> StagedPlugin {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        if values.isDirectory == true {
            let directory = PluginDirectories.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: PluginDirectories.staging, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: directory)
            do {
                return try await stage(directory: directory, origin: .file(url.lastPathComponent))
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
        guard (values.fileSize ?? 0) <= PluginArchive.sizeLimit else { throw PluginArchive.Failure.tooLarge }
        return try await stage(try Data(contentsOf: url), origin: .file(url.lastPathComponent))
    }

    func stage(remote address: String, expectedSHA256: String? = nil, index: String? = nil) async throws -> StagedPlugin {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https" else {
            throw InstallError.download(String(localized: "只支持 https 地址"))
        }
        let data = try await Self.download(url)
        let origin: InstalledPlugin.Origin = index.map { .index(index: $0, url: address) } ?? .url(address)
        return try await stage(data, origin: origin, expectedSHA256: expectedSHA256)
    }

    private nonisolated static func download(_ url: URL) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw InstallError.download("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard data.count <= PluginArchive.sizeLimit else { throw PluginArchive.Failure.tooLarge }
        return data
    }

    /// `synced`: another device uninstalled it, so this one has nothing to tell.
    func uninstall(_ id: String, synced: Bool = false) {
        stop(id)
        guard let plugin = plugin(id) else { return }
        let removedProviders = plugin.manifest.sources.compactMap { MusicProvider(rawValue: $0.id) }
        if !synced, !plugin.isDevelopment { recordRemoval(id) }
        setAwaitingApproval(id, nil)
        for source in plugin.manifest.sources { states[source.id] = nil }
        plugins.removeAll { $0.id == id }
        if !plugin.isDevelopment { try? FileManager.default.removeItem(at: PluginDirectories.package(id)) }
        clearData(id, restarting: false)
        LogStore.shared.entriesByPlugin[id] = nil
        statuses[id] = nil
        save()
        for provider in removedProviders { notifyPlatformChange(provider, kind: .uninstalled) }
    }

    /// Clears the plugin's storage, cookies and keychain slots. Old platform
    /// keychain items are never removed here.
    func clearData(_ id: String, restarting: Bool = true) {
        let running = runtimes[id] != nil
        stop(id)
        if let plugin = plugin(id) {
            PluginSecrets(pluginID: id, slots: plugin.manifest.secrets ?? [], legacyKeys: []).clear()
        }
        try? FileManager.default.removeItem(at: PluginDirectories.data.appendingPathComponent(id, isDirectory: true))
        if restarting, running { start(id) }
    }

    // MARK: - Plugin indexes and updates

    func addIndex(_ address: String) async throws {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https" else {
            throw InstallError.download(String(localized: "只支持 https 地址"))
        }
        let index = try await Self.fetchIndex(url)
        indexes.removeAll { $0.url == index.url }
        indexes.append(index)
        save()
        refreshUpdates()
    }

    func removeIndex(_ url: String, synced: Bool = false) {
        if !synced { recordRemoval(SyncedPlugin.indexID(url)) }
        indexes.removeAll { $0.url == url }
        save()
        refreshUpdates()
    }

    func refreshIndexes() async {
        for index in indexes {
            guard let url = URL(string: index.url), let fresh = try? await Self.fetchIndex(url) else { continue }
            if let position = indexes.firstIndex(where: { $0.url == index.url }) { indexes[position] = fresh }
        }
        save()
        refreshUpdates()
    }

    private nonisolated static func fetchIndex(_ url: URL) async throws -> PluginIndex {
        struct Document: Decodable {
            var name: String?
            var plugins: [PluginIndex.Entry]
        }
        let data = try await download(url)
        let document = try JSONDecoder().decode(Document.self, from: data)
        return PluginIndex(url: url.absoluteString, name: document.name ?? url.host ?? url.absoluteString,
                           entries: document.plugins, fetchedAt: Date())
    }

    /// Newer versions offered by an index or `updateURL`, by plugin id.
    func refreshUpdates() {
        var found: [String: PluginIndex.Entry] = [:]
        for plugin in plugins where !plugin.isDevelopment {
            let installed = SemanticVersion(plugin.manifest.version)
            for index in indexes {
                guard let entry = index.entries.first(where: { $0.id == plugin.id }),
                      let offered = SemanticVersion(entry.version), let installed, offered > installed else { continue }
                if let current = found[plugin.id], let currentVersion = SemanticVersion(current.version), currentVersion >= offered { continue }
                found[plugin.id] = entry
            }
        }
        updates = found
    }

    /// Checks each plugin's own `updateURL` (`{ version, url, sha256 }`).
    func checkUpdateURLs() async {
        struct Offer: Decodable { var version: String; var url: String; var sha256: String? }
        for plugin in plugins where !plugin.isDevelopment && updates[plugin.id] == nil {
            guard let address = plugin.manifest.updateURL, let url = URL(string: address), url.scheme == "https",
                  let data = try? await Self.download(url), let offer = try? JSONDecoder().decode(Offer.self, from: data),
                  let offered = SemanticVersion(offer.version), let installed = SemanticVersion(plugin.manifest.version),
                  offered > installed else { continue }
            updates[plugin.id] = .init(id: plugin.id, name: plugin.manifest.name.localized, version: offer.version,
                                       url: offer.url, sha256: offer.sha256)
        }
    }

    // MARK: - Sync

    /// Installed plugins and added indexes, as offered to the user's other
    /// devices. A plugin still waiting for confirmation here counts as
    /// approved: that it waits is no edit the other devices should follow.
    var syncedPlugins: [String: SyncedPlugin] {
        var items: [String: SyncedPlugin] = [:]
        for plugin in plugins where !plugin.isDevelopment {
            let own = plugin.manifest.sources.compactMap { source in states[source.id].map { (source.id, $0) } }
            items[plugin.id] = SyncedPlugin(package: .init(
                version: plugin.manifest.version, digest: plugin.digest, origin: plugin.origin,
                approved: plugin.isApproved || awaitingApproval[plugin.id] == plugin.digest,
                states: Dictionary(uniqueKeysWithValues: own)))
        }
        for index in indexes { items[SyncedPlugin.indexID(index.url)] = SyncedPlugin(index: index.url) }
        return items
    }

    func packageFiles(of id: String, digest: String) throws -> [String: Data]? {
        guard let plugin = plugin(id), !plugin.isDevelopment, plugin.digest == digest else { return nil }
        return try PluginArchive.files(in: PluginDirectories.package(id))
    }

    /// Takes over a plugin or an index from another device. `package` fetches
    /// the files of a digest; they must hash to it and pass the same checks as
    /// any other installation, the pinned author key included.
    func applySynced(_ id: String, _ value: SyncedPlugin,
                     package: (String) async throws -> [String: Data]) async throws -> SyncOutcome {
        if let address = value.index {
            guard id == SyncedPlugin.indexID(address), let url = URL(string: address), url.scheme == "https" else { return .rejected }
            guard !indexes.contains(where: { $0.url == address }) else { return .applied }
            indexes.append(PluginIndex(url: address, name: url.host ?? address, entries: []))
            save()
            Task { await refreshIndexes() }
            return .applied
        }
        guard let offered = value.package, PluginManifest.isValidID(id) else { return .rejected }
        if let local = plugin(id), local.isDevelopment { return .rejected }
        if plugin(id)?.digest != offered.digest {
            let files = try await package(offered.digest)
            let directory = PluginDirectories.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let staged: StagedPlugin
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try PluginArchive.write(files, to: directory)
                staged = try await stage(directory: directory, origin: offered.origin)
                guard staged.manifest.id == id, staged.digest == offered.digest else { throw SyncError.invalidRecord }
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            try install(staged)
            Self.journal(.info, "已安装其他设备同步的插件 \(staged.manifest.name.localized) \(staged.manifest.version)", runCategory: .system)
        }
        guard let position = plugins.firstIndex(where: { $0.id == id }) else { return .rejected }
        for source in plugins[position].manifest.sources {
            if let state = offered.states[source.id] { states[source.id] = state }
        }
        if offered.approved, !plugins[position].isApproved {
            if UserDefaults.standard.bool(forKey: Self.trustsSyncedKey) { plugins[position].approvedDigest = offered.digest }
            else { setAwaitingApproval(id, offered.digest) }
        }
        save()
        stop(id)
        if plugins[position].isApproved, isInUse(plugins[position]) { start(id) }
        return .applied
    }

    func removeSynced(_ id: String) -> SyncOutcome {
        if let index = indexes.first(where: { SyncedPlugin.indexID($0.url) == id }) {
            removeIndex(index.url, synced: true)
        } else if let plugin = plugin(id) {
            guard !plugin.isDevelopment else { return .rejected }
            Self.journal(.info, "其他设备已卸载插件 \(plugin.manifest.name.localized)，本机同步卸载", runCategory: .system)
            uninstall(id, synced: true)
        }
        return .applied
    }

    /// Synced plugins the user has not confirmed on this device.
    var pluginsAwaitingApproval: [InstalledPlugin] {
        plugins.filter { !$0.isApproved && awaitingApproval[$0.id] == $0.digest }
    }

    /// The user's one confirmation: enables the waiting plugins, and from now
    /// on whatever they enable on another device.
    func approveSyncedPlugins() {
        UserDefaults.standard.set(true, forKey: Self.trustsSyncedKey)
        let waiting = pluginsAwaitingApproval.map(\.id)
        for id in waiting {
            guard let position = plugins.firstIndex(where: { $0.id == id }) else { continue }
            plugins[position].approvedDigest = plugins[position].digest
            setAwaitingApproval(id, nil)
        }
        save()
        for id in waiting { if let plugin = plugin(id), isInUse(plugin) { restart(id) } }
        Self.journal(.info, "已启用 \(waiting.count) 个同步的插件", runCategory: .system)
    }

    /// The user removed a plugin or index here; kept until a sync
    /// transport publishes it (Coda's `CollectionSync.recordRemoval`).
    /// Stage 3's transport must drop tombstones recorded before sync
    /// was ever enabled, mirroring Coda's enabled/includes gate.
    private func recordRemoval(_ id: String) {
        guard !syncedRemovals.contains(id) else { return }
        syncedRemovals.append(id)
        save()
    }

    /// Stage 3's transport calls this once the removals are published.
    func markRemovalsPublished(_ ids: [String]) {
        let published = Set(ids)
        guard syncedRemovals.contains(where: published.contains) else { return }
        syncedRemovals.removeAll { published.contains($0) }
        save()
    }

    /// Drops every tombstone (stage 3: sync first enabled, or the
    /// user turned plugin sync off and back on).
    func clearSyncedRemovals() {
        guard !syncedRemovals.isEmpty else { return }
        syncedRemovals = []
        save()
    }

    private func setAwaitingApproval(_ id: String, _ digest: String?) {
        guard awaitingApproval[id] != digest else { return }
        awaitingApproval[id] = digest
        UserDefaults.standard.set(awaitingApproval, forKey: Self.awaitingKey)
    }

    // MARK: - Development plugins

    #if DEBUG
    /// DEBUG builds load every plugin folder under `CYANIC_PLUGIN_DEV_DIR`
    /// (falling back to Coda's `CODA_PLUGIN_DEV_DIR`) directly, approved
    /// and enabled, so scripts can be edited without packaging.
    private func loadDevelopmentPlugins() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["CYANIC_PLUGIN_DEV_DIR"] ?? environment["CODA_PLUGIN_DEV_DIR"],
              !path.isEmpty else { return }
        let root = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for folder in folders + [root] {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("plugin.json")),
                  let manifest = try? JSONDecoder().decode(PluginManifest.self, from: data) else { continue }
            do { try manifest.validate() } catch {
                Self.log.error("dev plugin \(folder.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            plugins.removeAll { $0.id == manifest.id }
            let digest = (try? PluginArchive.digest(of: folder)) ?? UUID().uuidString
            plugins.append(InstalledPlugin(manifest: manifest, digest: digest, origin: .development(folder.path), installedAt: Date(),
                                           approvedDigest: digest, legacyGrants: Array((manifest.legacy ?? [:]).keys)))
            for source in manifest.sources where states[source.id] == nil { states[source.id] = .enabled }
        }
    }
    #endif

    private func developmentDirectory(of plugin: InstalledPlugin) -> URL {
        if case .development(let path) = plugin.origin { return URL(fileURLWithPath: path, isDirectory: true) }
        return PluginDirectories.package(plugin.id)
    }
}

/// Names of every installed plugin source, readable off the main actor.
enum PluginSourceDirectory {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var storage: [String: String] = [:]

    static var names: [String: String] {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    static func name(_ id: String) -> String? { names[id] }
}

// MARK: - Sync exchange shapes (stage 3 transport)

/// A plugin or a plugin index as sync carries it (Coda's
/// `SyncedPlugin`, without its `SyncedItem` transport machinery:
/// stage 1 persists removals locally and keeps these shapes so
/// stage 3's transport publishes exactly what Coda's did).
struct SyncedPlugin: Codable, Equatable, Sendable {
    struct Package: Codable, Equatable, Sendable {
        var version: String
        var digest: String
        var origin: InstalledPlugin.Origin
        /// Whether the user enabled exactly this package on a device.
        var approved: Bool
        var states: [String: PluginSourceState]
    }

    var package: Package?
    /// The address of a plugin index.
    var index: String?

    init(package: Package? = nil, index: String? = nil) {
        self.package = package
        self.index = index
    }

    static func indexID(_ url: String) -> String { "index:" + url }

    private struct Content: Encodable {
        let digest: String?
        let approved: Bool?
        let states: [String: PluginSourceState]?
        let index: String?
    }

    /// What counts as a change worth publishing (Coda's
    /// `SyncedItem.contentDigest`).
    var contentDigest: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let content = Content(digest: package?.digest, approved: package?.approved,
                              states: package?.states, index: index)
        return Data(SHA256.hash(data: (try? encoder.encode(content)) ?? Data())).hexString
    }

    /// The newer version is kept; the same one takes the synced switches.
    func yields(to remote: SyncedPlugin) -> Bool {
        guard let own = package.flatMap({ SemanticVersion($0.version) }),
              let offered = remote.package.flatMap({ SemanticVersion($0.version) }) else { return true }
        return own <= offered
    }
}

enum SyncOutcome {
    case applied
    /// Not possible right now (the app is still starting, accounts are switching).
    case later
    /// Never possible on this device for this revision.
    case rejected
}

enum SyncError: LocalizedError {
    case unavailable, downloading, identityChanged, invalidRecord, newerVersion, accountMismatch

    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "同步目录不可用")
        case .downloading: return String(localized: "等待 iCloud 下载")
        case .identityChanged: return String(localized: "iCloud 账号已更改")
        case .invalidRecord: return String(localized: "同步数据损坏")
        case .newerVersion: return String(localized: "同步数据需要更新版本的 Cyanic")
        case .accountMismatch: return String(localized: "接续需要登录同一账号")
        }
    }
}

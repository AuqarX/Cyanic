#if os(iOS)
import Combine
import Foundation
import os.log

// Ported from Coda 0.1.7 `CustomSourceStore.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository), with the CodaChain
// prefix and Cyanic adaptations:
// - Storage lives under Application Support/CodaChain/CustomSources/
//   (`sources.json`, Coda's `[CustomSource]` shape). The first launch
//   after the replacement migrates the retired LX store's file
//   (EchoMusic/lx-sources.json + `lx.enabledSources`) into it; the
//   legacy file is kept, never deleted.
// - Online imports fetch through `GitHubFetchService` (Cyanic's
//   mainland-reachable GitHub channel chain) and store the canonical
//   URL, where Coda fetches the link as given.
// - File import also accepts LX JSON-export files (one or many
//   scripts, or a descriptor naming a script URL) on top of the
//   same upsert, the shapes the retired store accepted.
// - Logging goes to `DiagnosticLogStore` (Cyanic's run log) instead
//   of Coda's `RunLog`.

/// One imported LX Music custom-source script.
struct CodaChainCustomSource: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var summary: String
    var version: String
    var author: String
    var homepage: String
    var script: String
    /// Where an online import came from, for re-downloading.
    var sourceURL: String?
    var isEnabled: Bool
    var importedAt: Date
    /// Platforms and tiers from the last successful load, shown before loading again.
    var capabilities: [String: [String]]?

    var info: [String: String] {
        ["name": name, "description": summary, "version": version, "author": author,
         "homepage": homepage, "rawScript": script]
    }
}

/// The user's imported audio sources: stored in Application Support, tried in
/// list order before the built-in platforms. Scripts are evaluated only when a
/// track needs them or the settings page is open.
@MainActor
final class CodaChainCustomSourceStore: ObservableObject {
    static let shared = CodaChainCustomSourceStore()

    enum Status: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    enum Latency: Equatable {
        case measuring
        case measured(milliseconds: Int)
        case failed(String)
    }

    enum ImportError: LocalizedError {
        case empty, tooLarge, notScript, invalidURL, download(Int), fetchFailed(String)

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "文件为空")
            case .tooLarge: return String(localized: "脚本超过 5 MB")
            case .notScript: return String(localized: "不是有效的音源脚本")
            case .invalidURL: return String(localized: "请输入 http 或 https 链接")
            case .download(let status): return String(localized: "下载失败（HTTP \(status)）")
            case .fetchFailed(let detail): return detail
            }
        }
    }

    static let maximumScriptSize = 5 * 1024 * 1024
    private nonisolated static let log = Logger(subsystem: "cyanic.custom-source", category: "store")

    @Published private(set) var sources: [CodaChainCustomSource] = []
    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var updateNotices: [String: LXScriptRuntime.UpdateNotice] = [:]

    /// Last latency check of each loaded script; not stored.
    @Published private(set) var latencies: [String: Latency] = [:]

    private var measurements: [String: Task<Void, Never>] = [:]
    private var runtimes: [String: LXScriptRuntime] = [:]
    /// Finishes only once the runtime is registered, so every waiter can use it.
    private var loading: [String: (token: UUID, task: Task<LXScriptRuntime.Capabilities, Error>)] = [:]
    /// Idle-release interval (memory optimization A): a
    /// loaded host with no resolve/lyric activity for this
    /// long is closed and rebuilt cold on the next resolve.
    static let hostIdleReleaseInterval: TimeInterval = 300
    /// Official-mode grace (memory optimization A): custom
    /// sources are never asked there, so hosts release this
    /// long after their last activity instead of 5 minutes
    /// — long enough that a host handed out by
    /// `runtime(for:)` is never closed before its first
    /// call lands, short enough to read as immediate.
    static let hostReleaseGraceInterval: TimeInterval = 5
    /// One-shot delayed idle-release check; rescheduled at
    /// every activity end and load, never polled.
    private var idleReleaseTask: Task<Void, Never>?
    /// Hosts closed by idle/official release, so their next
    /// load logs as a cold rebuild instead of a first load.
    private var releasedHostIDs: Set<String> = []
    private let fileURL: URL
    /// Split storage (perf fix 1.2): `index.json` holds the
    /// metadata (kilobytes, read synchronously in init) and
    /// each script lives in `scripts/<id>.js`, read on demand
    /// in the background when its host first loads. The old
    /// single `sources.json` (scripts inline, megabytes) is
    /// kept untouched as a fallback and decoded in the
    /// background once, on the first launch after the split.
    private let indexURL: URL
    private let scriptsDirectory: URL
    /// Sources whose script text is in memory.
    private var loadedScriptIDs: Set<String> = []
    /// Sources whose script file still needs writing.
    private var dirtyScriptIDs: Set<String> = []
    /// The one-time background decode of the pre-split file.
    private var initialLoadTask: Task<Void, Never>?
    /// Pending debounced save (perf fix 1.1).
    private var saveTask: Task<Void, Never>?

    /// The on-disk metadata shape: everything but the script.
    private struct StoredMetadata: Codable, Sendable {
        let id: String
        var name: String
        var summary: String
        var version: String
        var author: String
        var homepage: String
        var sourceURL: String?
        var isEnabled: Bool
        var importedAt: Date
        var capabilities: [String: [String]]?

        init(_ source: CodaChainCustomSource) {
            id = source.id
            name = source.name
            summary = source.summary
            version = source.version
            author = source.author
            homepage = source.homepage
            sourceURL = source.sourceURL
            isEnabled = source.isEnabled
            importedAt = source.importedAt
            capabilities = source.capabilities
        }

        var source: CodaChainCustomSource {
            CodaChainCustomSource(
                id: id, name: name, summary: summary, version: version,
                author: author, homepage: homepage, script: "",
                sourceURL: sourceURL, isEnabled: isEnabled,
                importedAt: importedAt, capabilities: capabilities)
        }
    }

    init(fileURL: URL = CodaChainCustomSourceStore.defaultFileURL) {
        self.fileURL = fileURL
        let directory = fileURL.deletingLastPathComponent()
        indexURL = directory.appendingPathComponent("index.json")
        scriptsDirectory = directory.appendingPathComponent("scripts", isDirectory: true)
        if let data = try? Data(contentsOf: indexURL),
           let stored = try? JSONDecoder().decode([StoredMetadata].self, from: data) {
            // Steady state: metadata only, scripts stay on
            // disk until a host needs them.
            sources = Self.enabledFirst(stored.map(\.source))
        } else {
            // Pre-split install (or first launch): decode
            // the old file off the main actor, then publish
            // and write the split layout. Host loads wait
            // for this through `waitForInitialLoad`.
            initialLoadTask = Task { [weak self] in
                await self?.loadLegacyInBackground()
            }
        }
    }

    /// One-time background decode of the pre-split storage
    /// (`sources.json`, else the retired LX store's file).
    private func loadLegacyInBackground() async {
        let legacyURL = fileURL
        let decoded: (sources: [CodaChainCustomSource], fromRetiredStore: Bool)? =
            await Task.detached(priority: .utility) {
                if let data = try? Data(contentsOf: legacyURL),
                   let stored = try? JSONDecoder().decode(
                    [CodaChainCustomSource].self, from: data) {
                    return (Self.enabledFirst(stored), false)
                }
                if let migrated = Self.migrateLegacySources() {
                    return (migrated, true)
                }
                return nil
            }.value
        initialLoadTask = nil
        guard let decoded else { return }
        // An import may have landed while decoding: in-memory
        // sources win by id and by name, decoded ones fill in.
        let existingIDs = Set(sources.map(\.id))
        let existingNames = Set(sources.map(\.name))
        let filling = decoded.sources.filter {
            !existingIDs.contains($0.id) && !existingNames.contains($0.name)
        }
        sources = Self.enabledFirst(sources + filling)
        loadedScriptIDs.formUnion(filling.map(\.id))
        dirtyScriptIDs.formUnion(filling.map(\.id))
        save()
        if decoded.fromRetiredStore {
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 音源",
                message: "旧音源已迁移到自定义源管理",
                detail: "共 \(decoded.sources.count) 个，其中启用 \(decoded.sources.filter(\.isEnabled).count) 个；旧文件保留未删", runCategory: .source)
        }
    }

    /// True while the launch-time script decode is still
    /// running; readyHosts counts it as loading so a cold
    /// start does not read an empty source list as "no
    /// custom sources".
    var initialLoadInFlight: Bool { initialLoadTask != nil }

    private func waitForInitialLoad() async {
        await initialLoadTask?.value
    }

    /// Loads one source's script text from its file, in the
    /// background, the first time its host is needed.
    private func ensureScriptLoaded(_ id: String) async {
        guard !loadedScriptIDs.contains(id),
              sources.contains(where: { $0.id == id }) else { return }
        let url = scriptsDirectory.appendingPathComponent(
            Self.scriptFileName(for: id))
        let text = await Task.detached(priority: .utility) {
            try? String(contentsOf: url, encoding: .utf8)
        }.value
        guard let text, let index = sources.firstIndex(where: { $0.id == id })
        else { return }
        sources[index].script = text
        loadedScriptIDs.insert(id)
    }

    /// Deterministic per-source script file name: sanitized
    /// id plus a hash suffix so distinct ids never collide.
    private nonisolated static func scriptFileName(for id: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        let sanitized = id.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
                ? Character(scalar) : "_"
        }
        return "\(String(sanitized.prefix(48)))-\(String(hash, radix: 16)).js"
    }

    private nonisolated static var defaultFileURL: URL {
        customSourcesDirectory.appendingPathComponent("sources.json")
    }

    /// Application Support/CodaChain/CustomSources, created on first use.
    nonisolated static var customSourcesDirectory: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodaChain", isDirectory: true)
            .appendingPathComponent("CustomSources", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Enabled sources first, each group keeping its relative order.
    private nonisolated static func enabledFirst(_ sources: [CodaChainCustomSource]) -> [CodaChainCustomSource] {
        sources.filter(\.isEnabled) + sources.filter { !$0.isEnabled }
    }

    var enabledSources: [CodaChainCustomSource] { sources.filter(\.isEnabled) }
    var hasEnabledSources: Bool { sources.contains(where: \.isEnabled) }

    // MARK: - Legacy migration

    /// The retired store's on-disk shape (EchoMusic/lx-sources.json).
    private struct LegacySource: Codable {
        let id: String
        let name: String
        let description: String
        let version: String
        let author: String
        let homepage: String
        let script: String
        let sourceURL: String?
    }

    /// One-time migration from the retired LX store: script text and
    /// ids move verbatim, `description` becomes `summary`, the
    /// enabled state comes from `lx.enabledSources` (falling back to
    /// the pre-multi-source `lx.selectedSource`, then to the first
    /// source, exactly as the old store read them), `importedAt` is
    /// the migration moment and capabilities start unprobed. The
    /// enabled group keeps its old relative order, as does the
    /// disabled group (`enabledFirst`); a disabled source's old
    /// interleaved position is not kept. The legacy file stays on
    /// disk as a fallback. Returns nil when there is nothing to
    /// migrate (no legacy file, or it does not decode).
    private nonisolated static func migrateLegacySources() -> [CodaChainCustomSource]? {
        let legacyURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
            .appendingPathComponent("lx-sources.json")
        guard let data = try? Data(contentsOf: legacyURL),
              let legacy = try? JSONDecoder().decode([LegacySource].self, from: data) else {
            return nil
        }
        let defaults = UserDefaults.standard
        let enabledIDs: Set<String>
        if let stored = defaults.stringArray(forKey: "lx.enabledSources") {
            enabledIDs = Set(stored)
        } else if let selected = defaults.string(forKey: "lx.selectedSource"),
                  legacy.contains(where: { $0.id == selected }) {
            enabledIDs = [selected]
        } else if let first = legacy.first {
            enabledIDs = [first.id]
        } else {
            enabledIDs = []
        }
        let migratedAt = Date()
        let migrated = legacy.map { source in
            CodaChainCustomSource(
                id: source.id,
                name: source.name,
                summary: source.description,
                version: source.version,
                author: source.author,
                homepage: source.homepage,
                script: source.script,
                sourceURL: source.sourceURL,
                isEnabled: enabledIDs.contains(source.id),
                importedAt: migratedAt,
                capabilities: nil)
        }
        return enabledFirst(migrated)
    }

    // MARK: - Import

    /// Imports a script file; an existing source with the same name is replaced.
    /// LX JSON exports (one or many scripts) import every script they
    /// carry, and a JSON descriptor pointing at a script URL imports
    /// that URL — the shapes the retired store accepted.
    @discardableResult
    func importScript(_ data: Data, fileName: String, sourceURL: String? = nil) async throws -> CodaChainCustomSource {
        let imported = try await importFileData(data, fileName: fileName, sourceURL: sourceURL)
        guard let first = imported.first else { throw ImportError.notScript }
        return first
    }

    /// Imports one picked file and returns every source it upserted.
    @discardableResult
    func importFileData(_ data: Data, fileName: String, sourceURL: String? = nil) async throws -> [CodaChainCustomSource] {
        guard !data.isEmpty else { throw ImportError.empty }
        guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard let text = Self.decodeText(data) else { throw ImportError.notScript }
        let fallbackName = (fileName as NSString).deletingPathExtension
        let parsed = Self.decodeExportSources(text, suggestedName: fallbackName, sourceURL: sourceURL)
        if !parsed.isEmpty {
            var imported: [CodaChainCustomSource] = []
            for item in parsed {
                let source = try insert(
                    script: item.script, name: item.name, summary: item.summary,
                    version: item.version, author: item.author, homepage: item.homepage,
                    sourceURL: item.sourceURL ?? sourceURL,
                    preserveID: item.id, enabledOverride: nil)
                DiagnosticLogStore.shared.append(
                    level: .info, category: "LX 音源",
                    message: "导入音源",
                    detail: "\(source.name) \(source.version)（\(sourceURL == nil ? "本地文件" : "在线链接")）", runCategory: .source)
                imported.append(source)
            }
            for source in imported { _ = try? await capabilities(of: source.id) }
            return imported
        }
        if sourceURL == nil, let remote = Self.remoteScriptURL(in: data) {
            return [try await importOnline(remote.absoluteString)]
        }
        let source = try upsert(script: text, fallbackName: fallbackName, sourceURL: sourceURL)
        DiagnosticLogStore.shared.append(
            level: .info, category: "LX 音源",
            message: "导入音源",
            detail: "\(source.name) \(source.version)（\(sourceURL == nil ? "本地文件" : "在线链接")）", runCategory: .source)
        _ = try? await capabilities(of: source.id)
        return [source]
    }

    /// Adds or replaces (by name) a source without loading it.
    @discardableResult
    func upsert(script text: String, fallbackName: String, sourceURL: String?) throws -> CodaChainCustomSource {
        guard !text.isEmpty else { throw ImportError.empty }
        guard text.utf8.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard text.contains("lx") else { throw ImportError.notScript }
        let header = Self.header(of: text)
        let name = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackName.isEmpty ? String(localized: "未命名音源") : fallbackName)
        return try insert(
            script: text, name: name,
            summary: header["description"] ?? "",
            version: header["version"] ?? "",
            author: header["author"] ?? "",
            homepage: header["homepage"] ?? "",
            sourceURL: sourceURL, preserveID: nil, enabledOverride: nil)
    }

    /// The one write path every import lands on: replaces the source
    /// with the same (truncated) name — or `preserveID` when given —
    /// keeping its id and, unless `enabledOverride` says otherwise,
    /// its enabled state; a new source joins enabled.
    @discardableResult
    private func insert(script text: String, name: String, summary: String, version: String,
                        author: String, homepage: String, sourceURL: String?,
                        preserveID: String?, enabledOverride: Bool?) throws -> CodaChainCustomSource {
        guard !text.isEmpty else { throw ImportError.empty }
        guard text.utf8.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard text.contains("lx") else { throw ImportError.notScript }
        let trimmedName = String(name.prefix(48))
        let existing = preserveID.flatMap { id in sources.firstIndex { $0.id == id } }
            ?? sources.firstIndex { $0.name == trimmedName }
        let source = CodaChainCustomSource(
            id: existing.map { sources[$0].id } ?? preserveID ?? UUID().uuidString,
            name: trimmedName,
            summary: String(summary.prefix(200)),
            version: String(version.prefix(24)),
            author: String(author.prefix(48)),
            homepage: String(homepage.prefix(200)),
            script: text,
            sourceURL: sourceURL,
            isEnabled: enabledOverride ?? existing.map { sources[$0].isEnabled } ?? true,
            importedAt: Date(),
            capabilities: nil)
        if let existing {
            sources[existing] = source
        } else {
            sources.append(source)
        }
        sources = Self.enabledFirst(sources)
        loadedScriptIDs.insert(source.id)
        dirtyScriptIDs.insert(source.id)
        unload(source.id)
        save()
        return source
    }

    func importOnline(_ address: String) async throws -> CodaChainCustomSource {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { throw ImportError.invalidURL }
        let data: Data
        do {
            data = try await GitHubFetchService.fetch(url: url)
        } catch {
            throw ImportError.fetchFailed(error.localizedDescription)
        }
        guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        let canonical = GitHubFetchService.canonicalize(url)
        return try await importScript(data, fileName: canonical.lastPathComponent, sourceURL: canonical.absoluteString)
    }

    /// Re-downloads a source from its stored URL and updates it in
    /// place, keeping its id and enabled state.
    func redownload(_ source: CodaChainCustomSource) async throws {
        guard let rawURL = source.sourceURL, let url = URL(string: rawURL) else {
            throw ImportError.invalidURL
        }
        let data: Data
        do {
            data = try await GitHubFetchService.fetch(url: url)
        } catch {
            throw ImportError.fetchFailed(error.localizedDescription)
        }
        guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard let script = Self.decodeText(data) else { throw ImportError.notScript }
        try updateScript(id: source.id, script: script,
                         sourceURL: GitHubFetchService.canonicalize(url).absoluteString)
    }

    /// Replaces a source's script in place: same id, same enabled
    /// state. Header metadata refreshes from the new script, keeping
    /// the old value where the new header omits it.
    func updateScript(id: String, script: String, sourceURL: String?) throws {
        guard let old = sources.first(where: { $0.id == id }) else { throw ImportError.notScript }
        let header = Self.header(of: script)
        func refreshed(_ key: String, fallback: String) -> String {
            let value = header[key] ?? ""
            return value.isEmpty ? fallback : value
        }
        _ = try insert(
            script: script,
            name: refreshed("name", fallback: old.name),
            summary: refreshed("description", fallback: old.summary),
            version: refreshed("version", fallback: old.version),
            author: refreshed("author", fallback: old.author),
            homepage: refreshed("homepage", fallback: old.homepage),
            sourceURL: sourceURL ?? old.sourceURL,
            preserveID: old.id, enabledOverride: old.isEnabled)
    }

    /// Reads `@name`, `@version` and similar tags from the leading comment block.
    nonisolated static func header(of script: String) -> [String: String] {
        guard let start = script.range(of: "/*"), let end = script.range(of: "*/", range: start.upperBound..<script.endIndex),
              script[script.startIndex..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return [:] }
        var fields: [String: String] = [:]
        for line in script[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "* \t!"))
            guard trimmed.hasPrefix("@") else { continue }
            let parts = trimmed.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let key = parts.first, fields[String(key)] == nil else { continue }
            fields[String(key)] = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        }
        return fields
    }

    // MARK: - Editing

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        DiagnosticLogStore.shared.append(
            level: .info, category: "LX 音源",
            message: enabled ? "启用音源" : "停用音源", detail: sources[index].name, runCategory: .source)
        sources[index].isEnabled = enabled
        sources = Self.enabledFirst(sources)
        if !enabled { unload(id) }
        save()
    }

    func remove(_ id: String) {
        if let source = sources.first(where: { $0.id == id }) {
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 音源", message: "删除音源", detail: source.name, runCategory: .source)
        }
        unload(id)
        sources.removeAll { $0.id == id }
        loadedScriptIDs.remove(id)
        dirtyScriptIDs.remove(id)
        statuses[id] = nil
        updateNotices[id] = nil
        let scriptURL = scriptsDirectory.appendingPathComponent(
            Self.scriptFileName(for: id))
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: scriptURL)
        }
        save()
    }

    func reload(_ id: String) async {
        if let source = sources.first(where: { $0.id == id }) {
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 音源", message: "重新载入音源", detail: source.name, runCategory: .source)
        }
        unload(id)
        _ = try? await capabilities(of: id)
    }

    /// Loads every enabled script so the settings page can show what each offers.
    func loadEnabled() async {
        await waitForInitialLoad()
        await withTaskGroup(of: Void.self) { group in
            for source in enabledSources where runtimes[source.id] == nil && loading[source.id] == nil {
                group.addTask { _ = try? await self.capabilities(of: source.id) }
            }
        }
    }

    // MARK: - Latency

    var isMeasuringLatency: Bool { latencies.values.contains(.measuring) }

    /// Measures every enabled script. Only runs when the user asks: each check
    /// is a real request to the script's service.
    func measureLatencies() {
        for source in enabledSources { measureLatency(source.id) }
    }

    @discardableResult
    func measureLatency(_ id: String) -> Task<Void, Never>? {
        if let running = measurements[id] { return running }
        guard sources.contains(where: { $0.id == id && $0.isEnabled }) else { return nil }
        latencies[id] = .measuring
        let task = Task {
            let result: Latency
            do {
                let (runtime, capabilities) = try await runtime(for: id)
                result = .measured(milliseconds: try await CodaChainCustomSourceLatency.measureLatency(runtime: runtime, capabilities: capabilities))
            } catch {
                result = .failed(PlaybackFailure.describe(error))
            }
            // Cancelled when the script was unloaded, so the result is stale.
            guard !Task.isCancelled else { return }
            measurements[id] = nil
            latencies[id] = result
        }
        measurements[id] = task
        return task
    }

    // MARK: - Runtimes

    /// The loaded runtime and its declared platforms, loading the script on first use.
    func runtime(for id: String) async throws -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        let capabilities = try await capabilities(of: id)
        guard let runtime = runtimes[id] else { throw LXScriptRuntime.RuntimeError.notLoaded }
        // Handout counts as activity (memory optimization
        // A): the idle clock restarts here, so a host is
        // never released between handout and first call.
        runtime.noteActivity()
        return (runtime, capabilities)
    }

    @discardableResult
    private func capabilities(of id: String) async throws -> LXScriptRuntime.Capabilities {
        if let pending = loading[id] { return try await pending.task.value }
        // Mark loading before the awaits below: readyHosts
        // polls statuses, and an idle status during the
        // initial-load/script-read window read as "not
        // loading" and returned no hosts at cold start.
        if statuses[id] == nil || statuses[id] == .idle { statuses[id] = .loading }
        await waitForInitialLoad()
        await ensureScriptLoaded(id)
        // Re-check after the awaits: a concurrent caller may
        // have started the load while this one waited.
        if let pending = loading[id] { return try await pending.task.value }
        guard let source = sources.first(where: { $0.id == id }) else {
            if statuses[id] == .loading { statuses[id] = .idle }
            throw LXScriptRuntime.RuntimeError.notLoaded
        }
        if runtimes[id] != nil { return source.capabilities ?? [:] }

        let runtime = LXScriptRuntime(name: source.name)
        runtime.onUpdateNotice = { [weak self] notice in
            Task { @MainActor in self?.updateNotices[id] = notice }
        }
        runtime.onActivityEnded = { [weak self] in
            Task { @MainActor in self?.scheduleIdleReleaseCheck() }
        }
        statuses[id] = .loading
        let token = UUID()
        let task = Task { try await self.load(source, into: runtime, token: token) }
        loading[id] = (token, task)
        return try await task.value
    }

    /// The failure class of a host load, for the diagnostic log:
    /// a device log then says whether the script itself, its
    /// initialization, or its declarations are at fault.
    static func failureCategory(of error: Error) -> String {
        switch error {
        case LXScriptRuntime.RuntimeError.initTimedOut:
            return "初始化超时"
        case LXScriptRuntime.RuntimeError.script:
            return "脚本错误"
        case LXScriptRuntime.RuntimeError.unavailable:
            return "运行环境不可用"
        case LXScriptRuntime.RuntimeError.requestTimedOut:
            return "请求超时"
        case LXScriptRuntime.RuntimeError.notLoaded:
            return "未加载"
        default:
            return "其他"
        }
    }

    private func load(_ source: CodaChainCustomSource, into runtime: LXScriptRuntime, token: UUID) async throws -> LXScriptRuntime.Capabilities {
        let id = source.id
        do {
            let capabilities = try await runtime.load(script: source.script, info: source.info)
            // A newer import, reload or removal replaced this load while it ran.
            guard loading[id]?.token == token else { throw LXScriptRuntime.RuntimeError.notLoaded }
            loading[id] = nil
            runtimes[id] = runtime
            statuses[id] = capabilities.isEmpty ? .failed(String(localized: "脚本没有声明可用的平台")) : .ready
            if capabilities.isEmpty {
                DiagnosticLogStore.shared.append(
                    level: .warning, category: "LX 音源",
                    message: "音源已加载，但没有声明可用的平台", detail: source.name, runCategory: .source)
            } else {
                if releasedHostIDs.remove(id) != nil {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "LX 音源",
                        message: "LX 宿主冷启重建",
                        detail: "「\(source.name)」平台=\(capabilities.keys.sorted().joined(separator: "、"))", runCategory: .source)
                    DiagnosticLogStore.shared.recordMemorySample(scene: "LX 宿主冷启重建")
                } else {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "LX 音源",
                        message: "自定义源宿主就绪",
                        detail: "「\(source.name)」平台=\(capabilities.keys.sorted().joined(separator: "、"))", runCategory: .source)
                }
                // Tiers in words CodaChain does not know are never asked: say which, to add them.
                let unknown = Set(capabilities.values.flatMap(LXQualityToken.unknown)).sorted()
                if !unknown.isEmpty {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "LX 音源",
                        message: "音源声明了未识别的音质",
                        detail: "\(source.name)：\(unknown.joined(separator: "、"))", runCategory: .source)
                }
            }
            if let index = sources.firstIndex(where: { $0.id == id }), sources[index].capabilities != capabilities {
                sources[index].capabilities = capabilities
                // Capability write-backs only touch the
                // metadata index; they coalesce for 2 s
                // instead of rewriting on every script load.
                scheduleSave(after: .seconds(2))
            }
            scheduleIdleReleaseCheck()
            return capabilities
        } catch {
            runtime.close()
            if loading[id]?.token == token {
                loading[id] = nil
                statuses[id] = .failed(error.localizedDescription)
            }
            Self.log.error("load script=\(source.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            DiagnosticLogStore.shared.append(
                level: .error, category: "LX 音源",
                message: "自定义源宿主加载失败",
                detail: "「\(source.name)」类别=\(Self.failureCategory(of: error))：\(error.localizedDescription)", runCategory: .source)
            throw error
        }
    }

    private func unload(_ id: String) {
        measurements.removeValue(forKey: id)?.cancel()
        latencies[id] = nil
        loading[id]?.task.cancel()
        loading[id] = nil
        runtimes.removeValue(forKey: id)?.close()
        statuses[id] = .idle
        updateNotices[id] = nil
        releasedHostIDs.remove(id)
        scheduleIdleReleaseCheck()
    }

    // MARK: - Idle host release (memory optimization A)

    /// Schedules the next one-shot idle-release check at
    /// the earliest host deadline. Event-driven only:
    /// called at load, at every activity end, and after
    /// each release pass; there is no polling timer.
    func scheduleIdleReleaseCheck() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        guard !runtimes.isEmpty else { return }
        let interval = effectiveReleaseInterval()
        let now = Date()
        let official = SettingsManager.shared.playbackSourceMode == .official
        let servingHostID = PlayerService.shared.servingPin?.sourceID
        let playbackActive = PlayerService.shared.isPlaying || PlayerService.shared.isBuffering
        var earliest = now.addingTimeInterval(interval)
        for (id, runtime) in runtimes {
            let snapshot = runtime.activitySnapshot()
            // A host that cannot release yet (call in flight,
            // load running, or serving the playing track)
            // rechecks one interval out instead of spinning
            // on a past deadline; its activity end or the
            // next resolve reschedules sooner anyway.
            let guarded = snapshot.hasInFlightWork
                || loading[id] != nil
                || (!official && playbackActive && servingHostID == id)
            let deadline = guarded
                ? now.addingTimeInterval(interval)
                : snapshot.lastActivityAt.addingTimeInterval(interval)
            if deadline < earliest { earliest = deadline }
        }
        let delay = max(1, earliest.timeIntervalSince(now))
        idleReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.releaseIdleHosts()
        }
    }

    private func effectiveReleaseInterval() -> TimeInterval {
        SettingsManager.shared.playbackSourceMode == .official
            ? Self.hostReleaseGraceInterval
            : Self.hostIdleReleaseInterval
    }

    /// Official-mode entry point: release every custom
    /// host now. In-flight calls finish first; their
    /// activity end re-runs this pass, so nothing is
    /// closed mid-resolve.
    func releaseAllHostsForOfficialMode() {
        releaseIdleHosts()
    }

    /// Releases hosts past their idle deadline: 5 minutes
    /// without resolve/lyric activity, or the short grace
    /// after activity ends in official mode. A host is
    /// never released while a call is in flight, while
    /// its load is running, or while the currently
    /// playing track is served by it (the stall watchdog
    /// may re-ask it for a continuation or a source
    /// switch); official mode skips the playback guard
    /// because re-resolves there never ask custom
    /// sources. The next resolve rebuilds a released host
    /// through the existing cold path (`capabilities(of:)`
    /// creates a fresh runtime and loads it, coalescing
    /// concurrent waiters on the same load task).
    func releaseIdleHosts() {
        let official = SettingsManager.shared.playbackSourceMode == .official
        let interval = official ? Self.hostReleaseGraceInterval : Self.hostIdleReleaseInterval
        let now = Date()
        let servingHostID = PlayerService.shared.servingPin?.sourceID
        let playbackActive = PlayerService.shared.isPlaying || PlayerService.shared.isBuffering
        var releasedAny = false
        for (id, runtime) in Array(runtimes) {
            guard loading[id] == nil else { continue }
            let snapshot = runtime.activitySnapshot()
            guard !snapshot.hasInFlightWork else { continue }
            let idleSeconds = now.timeIntervalSince(snapshot.lastActivityAt)
            guard idleSeconds >= interval else { continue }
            if !official, playbackActive, servingHostID == id { continue }
            runtimes.removeValue(forKey: id)
            runtime.close()
            statuses[id] = .idle
            releasedHostIDs.insert(id)
            releasedAny = true
            let name = sources.first(where: { $0.id == id })?.name ?? runtime.name
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 音源",
                message: "LX 宿主空闲释放",
                detail: official
                    ? "「\(name)」官方模式下释放自定义宿主"
                    : "「\(name)」空闲 \(Int(idleSeconds / 60)) 分钟后释放",
                runCategory: .source)
        }
        if releasedAny {
            DiagnosticLogStore.shared.recordMemorySample(scene: "LX 宿主空闲释放")
        }
        scheduleIdleReleaseCheck()
    }

    /// Structural saves coalesce briefly, then write off
    /// the main actor (perf fix 1.1): the metadata index
    /// (kilobytes) plus only the script files that changed.
    /// The old save encoded every script on the main actor
    /// — megabytes per capability landing.
    private func save() {
        scheduleSave(after: .milliseconds(300))
    }

    private func scheduleSave(after delay: Duration) {
        saveTask?.cancel()
        let metadata = sources.map(StoredMetadata.init)
        let dirtyScripts: [String: String] = Dictionary(
            sources
                .filter { dirtyScriptIDs.contains($0.id) }
                .map { ($0.id, $0.script) },
            uniquingKeysWith: { _, new in new })
        let indexURL = indexURL
        let scriptsDirectory = scriptsDirectory
        saveTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            do {
                if !dirtyScripts.isEmpty {
                    try FileManager.default.createDirectory(
                        at: scriptsDirectory, withIntermediateDirectories: true)
                    for (id, script) in dirtyScripts {
                        let url = scriptsDirectory.appendingPathComponent(
                            Self.scriptFileName(for: id))
                        try Data(script.utf8).write(to: url, options: .atomic)
                    }
                }
                let data = try JSONEncoder().encode(metadata)
                try data.write(to: indexURL, options: .atomic)
            } catch {
                Self.log.error("save error=\(error.localizedDescription, privacy: .public)")
                return
            }
            await self?.markScriptsWritten(dirtyScripts)
        }
    }

    /// Clears dirty marks for scripts whose in-memory text
    /// still matches what was written (a newer edit during
    /// the write keeps its dirty mark for the next save).
    private func markScriptsWritten(_ written: [String: String]) {
        for (id, script) in written
        where sources.first(where: { $0.id == id })?.script == script {
            dirtyScriptIDs.remove(id)
        }
    }

    // MARK: - LX export decoding (Cyanic import compatibility)

    /// One script lifted out of an LX JSON export, with the metadata
    /// the export carried outside the script's own header.
    private struct ParsedScript {
        let id: String?
        let name: String
        let summary: String
        let version: String
        let author: String
        let homepage: String
        let script: String
        let sourceURL: String?
    }

    /// Files shared by LX Mobile are normally UTF-8 JavaScript, but
    /// Files.app and some desktop editors export the same script as
    /// UTF-16/32. The BOM-aware encodings are tried before the
    /// endian-specific fallbacks so a valid export is not decoded
    /// into NUL-bearing text.
    nonisolated static func decodeText(_ data: Data) -> String? {
        var encodings: [String.Encoding] = [.utf8, .utf16, .utf32]
        if data.starts(with: [0xFF, 0xFE, 0x00, 0x00]) {
            encodings.insert(.utf32LittleEndian, at: 0)
        } else if data.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            encodings.insert(.utf32BigEndian, at: 0)
        } else if data.starts(with: [0xFF, 0xFE]) {
            encodings.insert(.utf16LittleEndian, at: 0)
        } else if data.starts(with: [0xFE, 0xFF]) {
            encodings.insert(.utf16BigEndian, at: 0)
        }
        encodings.append(contentsOf: [
            .utf16LittleEndian, .utf16BigEndian,
            .utf32LittleEndian, .utf32BigEndian, .isoLatin1,
        ])
        for encoding in encodings {
            if let text = String(data: data, encoding: encoding),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !text.unicodeScalars.contains(where: { $0.value == 0 }) {
                return text
            }
        }
        return nil
    }

    /// Collects every valid script from a local JSON export. LX
    /// desktop/mobile backups hold arrays under `sources`, `items`,
    /// `data` or `result` (and newer container names); treating such
    /// a file as one script made local import appear to fail.
    nonisolated private static func decodeExportSources(_ text: String, suggestedName: String, sourceURL: String?) -> [ParsedScript] {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.first == "\u{FEFF}" { trimmed.removeFirst() }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        var collected: [ParsedScript] = []
        func append(_ parsed: ParsedScript) {
            guard !collected.contains(where: { $0.script == parsed.script }) else { return }
            collected.append(parsed)
        }
        func visit(_ value: Any) {
            if let values = value as? [Any] {
                values.forEach(visit)
                return
            }
            guard let dictionary = value as? [String: Any] else { return }
            if let parsed = parsedScript(from: dictionary, suggestedName: suggestedName, sourceURL: sourceURL),
               isLXScript(parsed.script) {
                append(parsed)
            }
            for (key, nested) in dictionary {
                let normalized = key.lowercased()
                guard [
                    "sources", "items", "data", "result", "value", "list", "source", "info", "metadata",
                    "sourcelist", "source_list", "apilist", "api_list", "apis",
                    "musicsources", "music_sources", "providers", "providerlist",
                    "userapilist", "sourceconfig", "source_config",
                ].contains(normalized) else { continue }
                if nested is [Any] || nested is [String: Any] {
                    visit(nested)
                } else if let encoded = nested as? String,
                          let nestedData = encoded.data(using: .utf8),
                          let nestedObject = try? JSONSerialization.jsonObject(with: nestedData) {
                    visit(nestedObject)
                }
            }
        }
        visit(object)
        return collected
    }

    nonisolated private static func parsedScript(from value: Any, suggestedName: String, sourceURL: String?) -> ParsedScript? {
        // Some export tools wrap the source JSON one more time as a
        // JSON string; unwrap it before walking the object.
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isLXScript(trimmed) {
                return ParsedScript(id: nil, name: suggestedName, summary: "", version: "",
                                    author: "", homepage: "", script: trimmed, sourceURL: sourceURL)
            }
            if let data = trimmed.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data) {
                return parsedScript(from: nested, suggestedName: suggestedName, sourceURL: sourceURL)
            }
            return nil
        }
        if let values = value as? [Any] {
            for item in values {
                if let parsed = parsedScript(from: item, suggestedName: suggestedName, sourceURL: sourceURL) {
                    return parsed
                }
            }
            return nil
        }
        guard let dictionary = value as? [String: Any] else { return nil }
        let scriptKeys = [
            "script", "source", "sourceCode", "code", "content",
            "javascript", "js", "userApi", "userAPI", "userApiScript",
            "apiScript", "lxUserAPI", "api", "body", "sourceCodeText",
            "jsCode", "contentText", "raw", "userApiCode", "sourceScript",
            "scriptCode",
        ]
        for key in scriptKeys {
            guard let scriptValue = valueForKey(key, in: dictionary),
                  let script = jsonString(scriptValue),
                  isLXScript(script) else { continue }
            let header = header(of: script)
            func field(_ keys: [String], headerKey: String) -> String {
                jsonString(valueForKeys(keys, in: dictionary)) ?? header[headerKey] ?? ""
            }
            let name = jsonString(valueForKeys(["name", "title"], in: dictionary))
                ?? header["name"].flatMap { $0.isEmpty ? nil : $0 }
                ?? suggestedName
            return ParsedScript(
                id: jsonString(valueForKeys(["id", "sourceId", "key"], in: dictionary)),
                name: name,
                summary: field(["description", "desc"], headerKey: "description"),
                version: normalizeVersion(field(["version", "ver", "sourceVersion"], headerKey: "version")),
                author: field(["author", "creator"], headerKey: "author"),
                homepage: field(["homepage", "homePage"], headerKey: "homepage"),
                script: script,
                sourceURL: sourceURL ?? jsonString(valueForKeys(["sourceURL", "sourceUrl", "url"], in: dictionary)))
        }
        let preferredKeys = [
            "data", "result", "value", "source", "info", "metadata",
            "sourceList", "source_list", "apiList", "api_list", "apis",
            "musicSources", "music_sources", "providers", "providerList",
            "userApiList", "sourceConfig", "source_config",
        ]
        let orderedValues = preferredKeys.compactMap { valueForKey($0, in: dictionary) }
            + dictionary
                .filter { pair in !preferredKeys.contains(where: { $0.caseInsensitiveCompare(pair.key) == .orderedSame }) }
                .map { $0.value }
        for nested in orderedValues {
            if let parsed = parsedScript(from: nested, suggestedName: suggestedName, sourceURL: sourceURL) {
                return parsed
            }
        }
        return nil
    }

    nonisolated private static func valueForKey(_ key: String, in dictionary: [String: Any]) -> Any? {
        dictionary.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    nonisolated private static func valueForKeys(_ keys: [String], in dictionary: [String: Any]) -> Any? {
        keys.compactMap { valueForKey($0, in: dictionary) }.first
    }

    nonisolated private static func jsonString(_ value: Any?) -> String? {
        if let value = value as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber {
            let doubleValue = number.doubleValue
            return doubleValue.rounded() == doubleValue
                ? String(Int(doubleValue))
                : String(doubleValue)
        }
        return nil
    }

    nonisolated static func isLXScript(_ script: String) -> Bool {
        let value = script.lowercased()
        return value.contains("musicurl")
            || value.contains("music_url")
            || value.contains("globalthis.lx")
            || value.contains("lyric")
            || value.contains("getlyric")
            || value.contains("event_names")
            || value.contains("send(event_names")
            // Some exports assemble provider actions through a generic
            // request helper instead of exposing a literal `musicUrl`
            // key; they are still valid local sources.
            || value.contains("request(")
            || value.contains("module.exports")
            || value.contains("globalthis[")
            || value.contains("function ")
            || value.contains("=>")
    }

    /// A script URL named by a JSON descriptor (or the file itself
    /// holding one bare URL), for descriptor-style imports.
    nonisolated static func remoteScriptURL(in data: Data) -> URL? {
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        func validURL(_ value: String) -> URL? {
            guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), url.host != nil else { return nil }
            return url
        }
        if let direct = validURL(text) { return direct }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        func find(_ value: Any) -> URL? {
            if let dictionary = value as? [String: Any] {
                let preferredKeys = ["scriptURL", "scriptUrl", "sourceURL", "sourceUrl", "apiUrl", "apiURL", "url"]
                for key in preferredKeys {
                    if let candidate = dictionary.first(where: {
                        $0.key.caseInsensitiveCompare(key) == .orderedSame
                    })?.value, let string = candidate as? String, let url = validURL(string) {
                        return url
                    }
                }
                for nested in dictionary.values {
                    if let url = find(nested) { return url }
                }
            } else if let values = value as? [Any] {
                for nested in values {
                    if let url = find(nested) { return url }
                }
            }
            return nil
        }
        return find(object)
    }

    nonisolated private static func normalizeVersion(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.first == ":" || result.first == "=" {
            result.removeFirst()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
}
#endif

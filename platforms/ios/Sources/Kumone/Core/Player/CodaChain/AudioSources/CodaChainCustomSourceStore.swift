#if os(iOS)
import Combine
import Foundation
import os.log

// Ported from Coda 0.1.7 `CustomSourceStore.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository), with the CodaChain
// prefix. Storage is Coda's single `sources.json` in Application
// Support/CodaChain/CustomSources, saved synchronously; scripts
// are evaluated only when a track needs them or the settings page
// is open, and a loaded runtime is held until its source is
// disabled, removed, replaced or reloaded. Logging goes to
// `DiagnosticLogStore` (Cyanic's run log) instead of Coda's
// `RunLog`. Two one-time migrations feed the single file: the
// split index/scripts layout and the retired LX store's file;
// both legacy files are kept, never deleted.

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
        case empty, tooLarge, notScript, invalidURL, download(Int)

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "文件为空")
            case .tooLarge: return String(localized: "脚本超过 5 MB")
            case .notScript: return String(localized: "不是有效的音源脚本")
            case .invalidURL: return String(localized: "请输入 http 或 https 链接")
            case .download(let status): return String(localized: "下载失败（HTTP \(status)）")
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
    private let fileURL: URL

    init(fileURL: URL = CodaChainCustomSourceStore.defaultFileURL) {
        self.fileURL = fileURL
        // The split layout and the single file can both be on
        // disk (each migration keeps the older files); whichever
        // was written last is the current state.
        let directory = fileURL.deletingLastPathComponent()
        let indexURL = directory.appendingPathComponent("index.json")
        func modified(_ url: URL) -> Date {
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
        }
        let splitIsNewer = modified(indexURL) > modified(fileURL)
        let single = (try? Data(contentsOf: fileURL))
            .flatMap { try? JSONDecoder().decode([CodaChainCustomSource].self, from: $0) }
        if !splitIsNewer, let single {
            sources = Self.enabledFirst(single)
        } else if let migrated = Self.migrateSplitLayout(directory: directory)
                    ?? single.map(Self.enabledFirst)
                    ?? Self.migrateLegacySources() {
            sources = migrated
            save()
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 音源",
                message: "旧音源已迁移到自定义源管理",
                detail: "共 \(migrated.count) 个，其中启用 \(migrated.filter(\.isEnabled).count) 个；旧文件保留未删", runCategory: .source)
        }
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

    // MARK: - One-time migrations

    /// The split layout's metadata shape: everything but the script.
    private struct StoredMetadata: Codable {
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
    }

    /// Deterministic per-source script file name of the split
    /// layout: sanitized id plus a hash suffix.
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

    /// Reads the split layout (`index.json` + `scripts/<id>.js`)
    /// into whole sources; nil when there is no split index.
    private nonisolated static func migrateSplitLayout(directory: URL) -> [CodaChainCustomSource]? {
        let indexURL = directory.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: indexURL),
              let stored = try? JSONDecoder().decode([StoredMetadata].self, from: data) else {
            return nil
        }
        let scriptsDirectory = directory.appendingPathComponent("scripts", isDirectory: true)
        let migrated = stored.map { metadata in
            CodaChainCustomSource(
                id: metadata.id, name: metadata.name, summary: metadata.summary,
                version: metadata.version, author: metadata.author, homepage: metadata.homepage,
                script: (try? String(
                    contentsOf: scriptsDirectory.appendingPathComponent(scriptFileName(for: metadata.id)),
                    encoding: .utf8)) ?? "",
                sourceURL: metadata.sourceURL, isEnabled: metadata.isEnabled,
                importedAt: metadata.importedAt, capabilities: metadata.capabilities)
        }
        return enabledFirst(migrated)
    }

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
    /// legacy file stays on disk as a fallback. Returns nil when
    /// there is nothing to migrate (no legacy file, or it does
    /// not decode).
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
    @discardableResult
    func importScript(_ data: Data, fileName: String, sourceURL: String? = nil) async throws -> CodaChainCustomSource {
        guard !data.isEmpty else { throw ImportError.empty }
        guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw ImportError.notScript
        }
        let source = try upsert(script: text, fallbackName: (fileName as NSString).deletingPathExtension, sourceURL: sourceURL)
        DiagnosticLogStore.shared.append(
            level: .info, category: "LX 音源",
            message: "导入音源",
            detail: "\(source.name) \(source.version)（\(sourceURL == nil ? "本地文件" : "在线链接")）", runCategory: .source)
        _ = try? await capabilities(of: source.id)
        return source
    }

    /// Adds or replaces (by name) a source without loading it.
    @discardableResult
    private func upsert(script text: String, fallbackName: String, sourceURL: String?) throws -> CodaChainCustomSource {
        guard !text.isEmpty else { throw ImportError.empty }
        guard text.utf8.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard text.contains("lx") else { throw ImportError.notScript }
        let header = Self.header(of: text)
        let name = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackName.isEmpty ? String(localized: "未命名音源") : fallbackName)
        let existing = sources.firstIndex { $0.name == String(name.prefix(48)) }
        let source = CodaChainCustomSource(
            id: existing.map { sources[$0].id } ?? UUID().uuidString,
            name: String(name.prefix(48)),
            summary: String((header["description"] ?? "").prefix(200)),
            version: String((header["version"] ?? "").prefix(24)),
            author: String((header["author"] ?? "").prefix(48)),
            homepage: String((header["homepage"] ?? "").prefix(200)),
            script: text,
            sourceURL: sourceURL,
            isEnabled: existing.map { sources[$0].isEnabled } ?? true,
            importedAt: Date(),
            capabilities: nil)
        if let existing {
            sources[existing] = source
        } else {
            sources.append(source)
        }
        sources = Self.enabledFirst(sources)
        unload(source.id)
        save()
        return source
    }

    func importOnline(_ address: String) async throws -> CodaChainCustomSource {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw ImportError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ImportError.download(http.statusCode)
        }
        return try await importScript(data, fileName: url.lastPathComponent, sourceURL: url.absoluteString)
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

    /// Reorders sources via drag-and-drop while keeping enabled
    /// sources grouped before disabled ones.
    func moveSource(_ id: String, to targetID: String) {
        guard id != targetID,
              let fromIndex = sources.firstIndex(where: { $0.id == id }),
              let toIndex = sources.firstIndex(where: { $0.id == targetID }) else { return }
        var reordered = sources
        let item = reordered.remove(at: fromIndex)
        reordered.insert(item, at: toIndex)
        let normalized = Self.enabledFirst(reordered)
        guard normalized.map(\.id) != sources.map(\.id) else { return }
        sources = normalized
        save()
    }

    func remove(_ id: String) {
        if let source = sources.first(where: { $0.id == id }) {
            DiagnosticLogStore.shared.append(
                level: .info, category: "LX 音源", message: "删除音源", detail: source.name, runCategory: .source)
        }
        unload(id)
        sources.removeAll { $0.id == id }
        statuses[id] = nil
        updateNotices[id] = nil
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
        return (runtime, capabilities)
    }

    /// Drops the resident runtime and loads the script
    /// afresh (fix168): the recovery path when a resolve
    /// finds the runtime missing or wedged — a memory
    /// reclaim or a replaced in-flight load rebuilds
    /// instead of reporting the script as never ready.
    func reloadRuntime(for id: String) async throws -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        if let pending = loading[id] {
            // Let an in-flight load settle first: cancelling
            // it would fail every other resolve waiting on
            // the same script. The load is bounded by the
            // runtime's init timeout, so this cannot hang.
            _ = try? await pending.task.value
            if runtimes[id] != nil { return try await runtime(for: id) }
        }
        unload(id)
        return try await runtime(for: id)
    }

    @discardableResult
    private func capabilities(of id: String) async throws -> LXScriptRuntime.Capabilities {
        if let pending = loading[id] { return try await pending.task.value }
        guard let source = sources.first(where: { $0.id == id }) else { throw LXScriptRuntime.RuntimeError.notLoaded }
        if runtimes[id] != nil { return source.capabilities ?? [:] }

        let runtime = LXScriptRuntime(name: source.name)
        runtime.onUpdateNotice = { [weak self] notice in
            Task { @MainActor in self?.updateNotices[id] = notice }
        }
        statuses[id] = .loading
        let token = UUID()
        let task = Task { try await self.load(source, into: runtime, token: token) }
        loading[id] = (token, task)
        return try await task.value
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
                DiagnosticLogStore.shared.append(
                    level: .info, category: "LX 音源",
                    message: "自定义源宿主就绪",
                    detail: "「\(source.name)」平台=\(capabilities.keys.sorted().joined(separator: "、"))", runCategory: .source)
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
                save()
            }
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
                detail: "「\(source.name)」：\(error.localizedDescription)", runCategory: .source)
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
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(sources)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("save error=\(error.localizedDescription, privacy: .public)")
        }
    }
}
#endif

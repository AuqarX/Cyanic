#if os(iOS)
import Foundation
import Observation
import SwiftUI
import UIKit

/// User-managed LX User API scripts. Moumusic ships no provider script: the
/// user chooses the source file exported by LX Music or another compatible
/// client, just like the upstream LX application.
@MainActor
@Observable
final class LXSourceStore {
    struct Source: Codable, Hashable, Identifiable {
        let id: String
        let name: String
        let description: String
        let version: String
        let author: String
        let homepage: String
        let script: String
        /// The download URL is metadata only. Playback always uses the local
        /// script, so an online source changing cannot silently change it.
        let sourceURL: String?
    }

    static let shared = LXSourceStore()

    private(set) var sources: [Source] = []
    private(set) var selectedID: String?
    private(set) var enabledIDs: [String] = []
    private(set) var lastImportCount = 0

    var selectedSource: Source? {
        guard let selectedID else { return nil }
        return sources.first { $0.id == selectedID }
    }

    /// Enabled sources in playback priority order: the `sources`
    /// array order is the priority, so enabled sources are tried
    /// top to bottom exactly as listed in the source manager.
    var playbackSources: [Source] {
        sources.filter { enabledIDs.contains($0.id) }
    }

    /// Keeps `enabledIDs` in `sources` order and `selectedID`
    /// pointing at the first enabled source (nil when every source
    /// is disabled, in which case playback uses official sources).
    private func syncEnabledAndSelected() {
        enabledIDs = sources.filter { enabledIDs.contains($0.id) }.map(\.id)
        selectedID = enabledIDs.first
        if let selectedID {
            UserDefaults.standard.set(selectedID, forKey: Self.selectedKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.selectedKey)
        }
    }

    private static let selectedKey = "lx.selectedSource"
    private static let enabledKey = "lx.enabledSources"
    private static let priorityMigrationKey = "lx.priorityOrderMigrated"

    /// build130：音源脚本 JSON 在后台解码（脚本总和
    /// 可达 MB 级，原 init 在主线程同步读+解码随
    /// 导入源数变贵）。解码落地前 sources 为空、
    /// 播放走官方源；一切变更入口先 ensureLoaded
    /// 同步补完，绝不在未加载态上落盘覆盖。
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    private init() {
        loadTask = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodePersisted()
            }.value
            guard let self, !Task.isCancelled, !self.isLoaded else { return }
            self.applyLoaded(decoded)
        }
    }

    private nonisolated static func decodePersisted() -> [Source] {
        let data = try? Data(contentsOf: fileURL)
        return (data.flatMap { try? JSONDecoder().decode([Source].self, from: $0) }) ?? []
    }

    private func ensureLoaded() {
        guard !isLoaded else { return }
        loadTask?.cancel()
        loadTask = nil
        applyLoaded(Self.decodePersisted())
    }

    private func applyLoaded(_ decoded: [Source]) {
        sources = decoded
        isLoaded = true
        loadTask = nil
        if let storedEnabled = UserDefaults.standard.stringArray(forKey: Self.enabledKey) {
            // A stored list is authoritative, including an empty one:
            // the user may have disabled every source on purpose.
            enabledIDs = sources.filter { storedEnabled.contains($0.id) }.map(\.id)
            migratePriorityOrderIfNeeded(storedEnabled: storedEnabled)
        } else {
            // Installs predating the multi-source list only persisted
            // the selected source; keep that one enabled.
            let legacySelected = UserDefaults.standard.string(forKey: Self.selectedKey)
            enabledIDs = sources.filter { $0.id == legacySelected }.map(\.id)
            if enabledIDs.isEmpty, let first = sources.first {
                enabledIDs = [first.id]
            }
        }
        syncEnabledAndSelected()
        persistEnabled()
    }

    /// One-time upgrade: the old model kept the list alphabetical
    /// and tried the selected source first, then the rest in
    /// enable order. Rewrite the stored order once so the new
    /// list-order priority reproduces exactly that playback order.
    private func migratePriorityOrderIfNeeded(storedEnabled: [String]) {
        guard !UserDefaults.standard.bool(forKey: Self.priorityMigrationKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.priorityMigrationKey)
        let legacySelected = UserDefaults.standard.string(forKey: Self.selectedKey)
        var priorityIDs: [String] = []
        if let legacySelected, storedEnabled.contains(legacySelected) {
            priorityIDs.append(legacySelected)
        }
        priorityIDs.append(contentsOf: storedEnabled.filter { $0 != legacySelected })
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reordered = priorityIDs.compactMap { byID[$0] }
        let listed = Set(priorityIDs)
        reordered.append(contentsOf: sources.filter { !listed.contains($0.id) })
        if reordered.map(\.id) != sources.map(\.id) {
            sources = reordered
            persist()
        }
    }

    func importScript(_ data: Data, suggestedName: String, sourceURL: String? = nil) throws {
        ensureLoaded()
        guard let raw = decodeText(data),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.invalidEncoding
        }

        let source = decodeExport(raw, suggestedName: suggestedName, sourceURL: sourceURL)
            ?? sourceFromHeader(raw, suggestedName: suggestedName, sourceURL: sourceURL)
        guard isLXScript(source.script) else {
            throw ImportError.invalidScript
        }
        commitImportedSources([source])
    }

    /// Imports either an inline LX script/export or a local JSON descriptor
    /// that points to its script URL. The latter is common when a source was
    /// exported from a desktop client or saved from a source catalogue.
    func importSourceData(_ data: Data, suggestedName: String) async throws {
        guard let raw = decodeText(data),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.invalidEncoding
        }

        // Beans accepts a full JSON export containing `sources` / `items`.
        // LX exports use the same shape, but the previous Moumusic importer
        // only picked the first matching script.  Import every valid script
        // from a local export and enable all of them in the preserved order.
        let localSources = decodeExportSources(
            raw,
            suggestedName: suggestedName,
            sourceURL: nil
        )
        if !localSources.isEmpty {
            commitImportedSources(localSources)
            return
        }

        do {
            try importScript(raw.data(using: .utf8) ?? data, suggestedName: suggestedName)
        } catch let error as ImportError {
            guard case .invalidScript = error,
                  let url = Self.remoteScriptURL(in: data) else { throw error }
            try await importOnlineScript(url.absoluteString)
        }
    }

    /// Adds imported sources in a single transaction so a multi-source file
    /// cannot leave the store half-updated when two entries share a name.
    /// A re-imported source keeps its position in the priority list;
    /// new sources join at the end, enabled.
    private func commitImportedSources(_ imported: [Source]) {
        ensureLoaded()
        for source in imported {
            if let index = sources.firstIndex(where: {
                $0.id == source.id || $0.name.caseInsensitiveCompare(source.name) == .orderedSame
            }) {
                sources[index] = source
            } else {
                sources.append(source)
            }
            if !enabledIDs.contains(source.id) {
                enabledIDs.append(source.id)
            }
        }
        lastImportCount = imported.count
        syncEnabledAndSelected()
        persist()
        LXUserAPIService.shared.loadSelectedSource()
    }

    /// Inserts or replaces one source without persisting, honouring
    /// the requested enabled state. Used by clipboard imports, where
    /// a source exported as disabled must stay disabled.
    @discardableResult
    private func upsertImported(
        script: String,
        suggestedName: String,
        sourceURL: String?,
        enabled: Bool
    ) -> Bool {
        guard isLXScript(script) else { return false }
        let source = decodeExport(script, suggestedName: suggestedName, sourceURL: sourceURL)
            ?? sourceFromHeader(script, suggestedName: suggestedName, sourceURL: sourceURL)
        guard isLXScript(source.script) else { return false }
        if let index = sources.firstIndex(where: {
            $0.id == source.id || $0.name.caseInsensitiveCompare(source.name) == .orderedSame
        }) {
            sources[index] = source
        } else {
            sources.append(source)
        }
        if enabled {
            if !enabledIDs.contains(source.id) { enabledIDs.append(source.id) }
        } else {
            enabledIDs.removeAll { $0 == source.id }
        }
        return true
    }

    /// Downloads and imports an LX User API script. The script remains local
    /// after import; the URL is metadata only and is never fetched at playback
    /// time. GitHub links (including proxy-wrapped ones) go through
    /// GitHubFetchService's channel chain; the stored URL is the
    /// canonical form so re-downloads and subscription matching work
    /// regardless of which proxy the user pasted.
    func importOnlineScript(_ rawURL: String) async throws {
        guard let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              url.host != nil else {
            throw ImportError.invalidURL
        }

        let data: Data
        do {
            data = try await GitHubFetchService.fetch(url: url)
        } catch {
            throw ImportError.fetchFailed(error.localizedDescription)
        }
        guard data.count <= 16_000_000 else { throw ImportError.tooLarge }

        let canonical = GitHubFetchService.canonicalize(url)
        let suggestedName = canonical.deletingPathExtension().lastPathComponent.isEmpty
            ? (canonical.host ?? "LX 音源")
            : canonical.deletingPathExtension().lastPathComponent
        try importScript(data, suggestedName: suggestedName, sourceURL: canonical.absoluteString)
    }

    /// Re-downloads a source from its stored URL and updates it in
    /// place, keeping its position and enabled state.
    func redownload(_ source: Source) async throws {
        guard let rawURL = source.sourceURL,
              let url = URL(string: rawURL) else {
            throw ImportError.invalidURL
        }
        let data: Data
        do {
            data = try await GitHubFetchService.fetch(url: url)
        } catch {
            throw ImportError.fetchFailed(error.localizedDescription)
        }
        guard data.count <= 16_000_000 else { throw ImportError.tooLarge }
        guard let script = decodeText(data),
              !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.invalidEncoding
        }
        try updateScript(id: source.id, script: script,
                         sourceURL: GitHubFetchService.canonicalize(url).absoluteString)
    }

    /// Replaces a source's script in place: same id, same position
    /// in the priority list, same enabled state. Header metadata
    /// (name/version/author) refreshes from the new script.
    func updateScript(id: String, script: String, sourceURL: String?) throws {
        ensureLoaded()
        guard let index = sources.firstIndex(where: { $0.id == id }) else {
            throw ImportError.invalidScript
        }
        guard isLXScript(script) else { throw ImportError.invalidScript }
        let old = sources[index]
        let parsed = sourceFromHeader(script, suggestedName: old.name,
                                      sourceURL: sourceURL ?? old.sourceURL)
        sources[index] = Source(
            id: old.id,
            name: parsed.name.isEmpty ? old.name : parsed.name,
            description: parsed.description.isEmpty ? old.description : parsed.description,
            version: parsed.version.isEmpty ? old.version : parsed.version,
            author: parsed.author.isEmpty ? old.author : parsed.author,
            homepage: parsed.homepage.isEmpty ? old.homepage : parsed.homepage,
            script: script,
            sourceURL: sourceURL ?? old.sourceURL
        )
        persist()
        LXUserAPIService.shared.loadSelectedSource()
    }

    // MARK: - Ordering

    func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        ensureLoaded()
        sources.move(fromOffsets: offsets, toOffset: destination)
        syncEnabledAndSelected()
        persist()
        LXUserAPIService.shared.loadSelectedSource()
    }

    func moveSource(id: String, by offset: Int) {
        ensureLoaded()
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard sources.indices.contains(target) else { return }
        move(fromOffsets: [index], toOffset: target > index ? target + 1 : target)
    }

    /// Reorders the whole list to the given id order (smart sort).
    /// Ids not listed keep their relative order at the end.
    func reorder(ids: [String]) {
        ensureLoaded()
        let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reordered = ids.compactMap { byID[$0] }
        let listed = Set(ids)
        reordered.append(contentsOf: sources.filter { !listed.contains($0.id) })
        sources = reordered
        syncEnabledAndSelected()
        persist()
        LXUserAPIService.shared.loadSelectedSource()
    }

    // MARK: - Clipboard export / import

    private struct ClipboardExport: Codable {
        struct Item: Codable {
            let name: String?
            let script: String
            let sourceURL: String?
            let isEnabled: Bool
        }
        var format = "cyanic.lx-sources"
        var version = 1
        let sources: [Item]
    }

    /// Every source in priority order, with script, origin URL and
    /// enabled state, as JSON for the clipboard.
    func exportData() throws -> String {
        ensureLoaded()
        let export = ClipboardExport(sources: sources.map {
            .init(name: $0.name, script: $0.script, sourceURL: $0.sourceURL,
                  isEnabled: enabledIDs.contains($0.id))
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(export), as: UTF8.self)
    }

    /// Imports a clipboard export, a single script/export, or
    /// download links (one per line). Returns how many sources
    /// were added or replaced.
    func importData(_ text: String) async throws -> Int {
        ensureLoaded()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.invalidEncoding }
        if let data = trimmed.data(using: .utf8),
           let export = try? JSONDecoder().decode(ClipboardExport.self, from: data),
           ["cyanic.lx-sources", "coda.custom-sources"].contains(export.format) {
            var count = 0
            for item in export.sources {
                if upsertImported(script: item.script, suggestedName: item.name ?? "剪贴板音源",
                                  sourceURL: item.sourceURL, enabled: item.isEnabled) {
                    count += 1
                }
            }
            guard count > 0 else { throw ImportError.invalidScript }
            lastImportCount = count
            syncEnabledAndSelected()
            persist()
            LXUserAPIService.shared.loadSelectedSource()
            return count
        }
        let lines = trimmed.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !lines.isEmpty, lines.allSatisfy({
            $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://")
        }) {
            var count = 0
            var lastError: Error?
            for line in lines {
                do {
                    try await importOnlineScript(line)
                    count += 1
                } catch {
                    lastError = error
                }
            }
            if count == 0, let lastError { throw lastError }
            return count
        }
        guard let data = trimmed.data(using: .utf8) else { throw ImportError.invalidEncoding }
        try await importSourceData(data, suggestedName: "剪贴板音源")
        return lastImportCount
    }

    // MARK: - GitHub subscription support

    enum SubscriptionApplyResult {
        case added
        case updated
        case unchanged
    }

    /// Header fields of a script, for subscription matching and
    /// update prompts. Empty strings when the header omits them.
    func parsedHeader(of script: String) -> (name: String, version: String, author: String) {
        let parsed = sourceFromHeader(script, suggestedName: "", sourceURL: nil)
        return (parsed.name, parsed.version, parsed.author)
    }

    func isRecognizedLXScript(_ script: String) -> Bool {
        isLXScript(script)
    }

    func source(matchingCanonicalURL canonical: String, name: String) -> Source? {
        sources.first { source in
            if let existing = source.sourceURL,
               GitHubFetchService.canonicalURLString(existing) == canonical {
                return true
            }
            return !name.isEmpty
                && source.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    /// Applies one script from a subscribed repository: an existing
    /// source (matched by canonical URL, then by name) is updated
    /// in place when its script differs; a new script is appended
    /// enabled at the end of the priority list.
    func applySubscriptionScript(script: String, sourceURL: String) throws -> SubscriptionApplyResult {
        ensureLoaded()
        guard isLXScript(script) else { throw ImportError.invalidScript }
        let parsed = sourceFromHeader(script, suggestedName: "GitHub 音源", sourceURL: sourceURL)
        let canonical = GitHubFetchService.canonicalURLString(sourceURL)
        if let match = source(matchingCanonicalURL: canonical, name: parsed.name) {
            if match.script == script {
                if match.sourceURL == nil {
                    try updateScript(id: match.id, script: script, sourceURL: sourceURL)
                }
                return .unchanged
            }
            try updateScript(id: match.id, script: script, sourceURL: sourceURL)
            return .updated
        }
        let source = Source(
            id: UUID().uuidString,
            name: parsed.name,
            description: parsed.description,
            version: parsed.version,
            author: parsed.author,
            homepage: parsed.homepage,
            script: script,
            sourceURL: sourceURL
        )
        sources.append(source)
        enabledIDs.append(source.id)
        syncEnabledAndSelected()
        persist()
        LXUserAPIService.shared.loadSelectedSource()
        return .added
    }

    /// Makes a source the preferred one: it moves to the top of
    /// the priority list and is enabled. Passing nil disables
    /// every source, so playback falls back to official sources.
    func select(_ id: String?) {
        ensureLoaded()
        // The iOS 26 search tab owns a native search field. Resigning it here
        // prevents a source tap in Settings from moving focus back to Search.
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        guard let id else {
            enabledIDs = []
            syncEnabledAndSelected()
            persistEnabled()
            LXUserAPIService.shared.loadSelectedSource()
            return
        }
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        if index > 0 {
            let source = sources.remove(at: index)
            sources.insert(source, at: 0)
        }
        if !enabledIDs.contains(id) {
            enabledIDs.append(id)
        }
        syncEnabledAndSelected()
        persist()
        LXUserAPIService.shared.loadSelectedSource()
    }

    func isEnabled(_ id: String) -> Bool {
        enabledIDs.contains(id)
    }

    /// Enables or disables a source. Disabling every source is
    /// allowed: playback then uses official sources only.
    func setEnabled(_ id: String, enabled: Bool) {
        ensureLoaded()
        guard sources.contains(where: { $0.id == id }) else { return }
        if enabled {
            if !enabledIDs.contains(id) { enabledIDs.append(id) }
        } else {
            enabledIDs.removeAll { $0 == id }
        }
        syncEnabledAndSelected()
        persistEnabled()
        LXUserAPIService.shared.loadSelectedSource()
    }

    func remove(_ source: Source) {
        ensureLoaded()
        sources.removeAll { $0.id == source.id }
        enabledIDs.removeAll { $0 == source.id }
        syncEnabledAndSelected()
        persist()
        LXUserAPIService.shared.loadSelectedSource()
    }

    enum ImportError: LocalizedError {
        case readFailed
        case invalidEncoding
        case invalidScript
        case invalidURL
        case downloadFailed
        case fetchFailed(String)
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .readFailed: return "无法读取所选文件，请先将文件下载到“文件”App后重试"
            case .invalidEncoding: return "无法读取音源文件，请选择 LX 导出的 .js、.json 或纯文本文件"
            case .invalidScript: return "这不是可识别的 LX User API 音源"
            case .invalidURL: return "请输入有效的 HTTP 或 HTTPS 音源链接"
            case .downloadFailed: return "音源下载失败，请检查链接和网络"
            case .fetchFailed(let detail): return detail
            case .tooLarge: return "音源文件超过 16 MB，已拒绝导入"
            }
        }
    }

    /// LX exports have existed in several shapes: some use a nested `info`
    /// object, some are arrays, and older exports encode `version` as a
    /// number. Decode all of those without losing the metadata shown in the
    /// source manager.
    private struct ExportMetadata: Decodable {
        let id: String?
        let name: String?
        let description: String?
        let desc: String?
        let version: String?
        let author: String?
        let homepage: String?
        let script: String?
        let sourceURL: String?
        let url: String?

        private enum CodingKeys: String, CodingKey {
            case id, name, description, desc, version, ver, sourceVersion
            case author, homepage, script, sourceURL, sourceUrl, url
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = Self.firstString(in: container, keys: [.id])
            name = Self.firstString(in: container, keys: [.name])
            description = Self.firstString(in: container, keys: [.description])
            desc = Self.firstString(in: container, keys: [.desc])
            version = Self.firstString(in: container, keys: [.version, .ver, .sourceVersion])
            author = Self.firstString(in: container, keys: [.author])
            homepage = Self.firstString(in: container, keys: [.homepage])
            script = Self.firstString(in: container, keys: [.script])
            sourceURL = Self.firstString(in: container, keys: [.sourceURL, .sourceUrl])
            url = Self.firstString(in: container, keys: [.url])
        }

        private static func firstString(
            in container: KeyedDecodingContainer<CodingKeys>,
            keys: [CodingKeys]
        ) -> String? {
            for key in keys {
                if let value = try? container.decode(String.self, forKey: key),
                   !value.isEmpty {
                    return value
                }
                if let value = try? container.decode(Int.self, forKey: key) {
                    return String(value)
                }
                if let value = try? container.decode(Double.self, forKey: key) {
                    return value.rounded() == value ? String(Int(value)) : String(value)
                }
            }
            return nil
        }
    }

    private struct Export: Decodable {
        private let metadata: ExportMetadata
        let info: ExportMetadata?

        init(from decoder: Decoder) throws {
            metadata = try ExportMetadata(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            info = try? container.decode(ExportMetadata.self, forKey: .info)
        }

        private enum CodingKeys: String, CodingKey {
            case info
        }

        var id: String? { metadata.id }
        var name: String? { metadata.name }
        var description: String? { metadata.description }
        var desc: String? { metadata.desc }
        var version: String? { metadata.version }
        var author: String? { metadata.author }
        var homepage: String? { metadata.homepage }
        var script: String? { metadata.script }
        var sourceURL: String? { metadata.sourceURL }
        var url: String? { metadata.url }
    }

    /// Files shared by LX Mobile are normally UTF-8 JavaScript, but Files.app
    /// and some desktop editors can export the same script as UTF-16. Do not
    /// turn an unknown byte stream into replacement characters: that would
    /// make a damaged file look like a valid script and fail much later in the
    /// JavaScript bridge.
    private func decodeText(_ data: Data) -> String? {
        // LX source files are UTF-8 by contract, but Files.app and desktop
        // editors can add a UTF-16/UTF-32 BOM. The BOM-aware encodings must be
        // tried before the endian-specific fallbacks, otherwise a valid JSON
        // export can be decoded as a string containing NUL characters.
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
            .utf16LittleEndian,
            .utf16BigEndian,
            .utf32LittleEndian,
            .utf32BigEndian,
            .isoLatin1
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

    private func decodeExport(
        _ raw: String,
        suggestedName: String,
        sourceURL: String?
    ) -> Source? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "\u{FEFF}" { text.removeFirst() }

        // JSON exports have changed shape across LX versions. Prefer a
        // permissive object walk before the older Decodable model so that
        // wrappers such as {"data": {"script": "..."}} and arrays from
        // desktop exports are accepted as well.
        if let source = decodeJSONExport(
            text,
            suggestedName: suggestedName,
            sourceURL: sourceURL
        ) {
            return source
        }

        var candidates = [text]
        if let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}"), start < end {
            let object = String(text[start...end])
            if object != text { candidates.append(object) }
        }

        for candidate in candidates {
            guard let data = candidate.data(using: .utf8) else { continue }
            let decoder = JSONDecoder()
            if let value = try? decoder.decode(Export.self, from: data),
               let source = makeSource(
                from: value,
                suggestedName: suggestedName,
                sourceURL: sourceURL
               ) {
                return source
            }
            if let values = try? decoder.decode([Export].self, from: data),
               let value = values.first(where: { $0.script != nil || $0.info?.script != nil }),
               let source = makeSource(
                from: value,
                suggestedName: suggestedName,
                sourceURL: sourceURL
               ) {
                return source
            }
        }
        return nil
    }

    private func makeSource(
        from value: Export,
        suggestedName: String,
        sourceURL: String?
    ) -> Source? {
        let metadata = value.info
        guard let script = value.script ?? metadata?.script,
              !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        func firstNonEmpty(_ values: [String?]) -> String? {
            values.first { value in
                guard let value else { return false }
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } ?? nil
        }

        return Source(
            id: firstNonEmpty([value.id, metadata?.id]) ?? UUID().uuidString,
            name: firstNonEmpty([value.name, metadata?.name]) ?? suggestedName,
            description: firstNonEmpty([value.description, value.desc, metadata?.description, metadata?.desc]) ?? "",
            version: normalizeVersion(firstNonEmpty([value.version, metadata?.version])),
            author: firstNonEmpty([value.author, metadata?.author]) ?? "",
            homepage: firstNonEmpty([value.homepage, metadata?.homepage]) ?? "",
            script: script,
            sourceURL: sourceURL ?? firstNonEmpty([value.sourceURL, value.url, metadata?.sourceURL, metadata?.url])
        )
    }

    private func decodeJSONExport(
        _ text: String,
        suggestedName: String,
        sourceURL: String?
    ) -> Source? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        return sourceFromJSONValue(
            object,
            suggestedName: suggestedName,
            sourceURL: sourceURL
        )
    }

    /// Collect all valid scripts from a local JSON export.  A number of LX
    /// desktop/mobile backups contain an array in `sources`, `items`, `data`
    /// or `result`; treating that file as a single source made local import
    /// appear to fail whenever its first entry was not the desired script.
    private func decodeExportSources(
        _ text: String,
        suggestedName: String,
        sourceURL: String?
    ) -> [Source] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        var collected: [Source] = []
        func append(_ source: Source) {
            guard !collected.contains(where: {
                $0.id == source.id || $0.script == source.script
            }) else { return }
            collected.append(source)
        }

        func visit(_ value: Any) {
            if let values = value as? [Any] {
                values.forEach(visit)
                return
            }
            guard let dictionary = value as? [String: Any] else { return }

            // `sourceFromJSONValue` understands metadata aliases and nested
            // JSON strings, so use it for each dictionary before walking
            // children.  A script source is terminal and has no need to walk
            // its text value again.
            if let source = sourceFromJSONValue(
                dictionary,
                suggestedName: suggestedName,
                sourceURL: sourceURL
            ), isLXScript(source.script) {
                append(source)
            }

            for (key, nested) in dictionary {
                let normalized = key.lowercased()
                guard [
                    "sources", "items", "data", "result", "value", "list", "source", "info", "metadata",
                    // Beans/ikun and newer LX mobile exports use these
                    // container names instead of the original `sources` key.
                    "sourcelist", "source_list", "apilist", "api_list", "apis",
                    "musicsources", "music_sources", "providers", "providerlist",
                    "userapilist", "sourceconfig", "source_config"
                ]
                    .contains(normalized) else { continue }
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

    private func sourceFromJSONValue(
        _ value: Any,
        suggestedName: String,
        sourceURL: String?
    ) -> Source? {
        // Some LX backup/export tools wrap the source JSON one more time as a
        // JSON string, for example {"data":"{\"script\":\"...\"}"}.
        // Unwrap that string before walking the object so local exports from
        // both desktop and mobile LX can be imported.
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isLXScript(trimmed) {
                return Source(
                    id: UUID().uuidString,
                    name: suggestedName,
                    description: "",
                    version: "",
                    author: "",
                    homepage: "",
                    script: trimmed,
                    sourceURL: sourceURL
                )
            }
            if let data = trimmed.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data) {
                return sourceFromJSONValue(
                    nested,
                    suggestedName: suggestedName,
                    sourceURL: sourceURL
                )
            }
            return nil
        }

        if let values = value as? [Any] {
            for item in values {
                if let source = sourceFromJSONValue(
                    item,
                    suggestedName: suggestedName,
                    sourceURL: sourceURL
                ) {
                    return source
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
            "scriptCode"
        ]
        for key in scriptKeys {
            guard let scriptValue = valueForKey(key, in: dictionary),
                  let script = jsonString(scriptValue),
                  isLXScript(script) else { continue }

            return Source(
                id: jsonString(valueForKeys(["id", "sourceId", "key"], in: dictionary))
                    ?? UUID().uuidString,
                name: jsonString(valueForKeys(["name", "title"], in: dictionary))
                    ?? suggestedName,
                description: jsonString(valueForKeys(["description", "desc"], in: dictionary))
                    ?? "",
                version: normalizeVersion(
                    jsonString(valueForKeys(["version", "ver", "sourceVersion"], in: dictionary))
                ),
                author: jsonString(valueForKeys(["author", "creator"], in: dictionary))
                    ?? "",
                homepage: jsonString(valueForKeys(["homepage", "homePage"], in: dictionary))
                    ?? "",
                script: script,
                sourceURL: sourceURL ?? jsonString(
                    valueForKeys(["sourceURL", "sourceUrl", "url"], in: dictionary)
                )
            )
        }

        // Search known wrapper fields first, then any remaining nested value.
        // The latter keeps imports compatible with future LX export wrappers.
        let preferredKeys = [
            "data", "result", "value", "source", "info", "metadata",
            "sourceList", "source_list", "apiList", "api_list", "apis",
            "musicSources", "music_sources", "providers", "providerList",
            "userApiList", "sourceConfig", "source_config"
        ]
        let orderedValues = preferredKeys.compactMap { valueForKey($0, in: dictionary) }
            + dictionary
                .filter { pair in !preferredKeys.contains(where: { $0.caseInsensitiveCompare(pair.key) == .orderedSame }) }
                .map { $0.value }
        for nested in orderedValues {
            if let source = sourceFromJSONValue(
                nested,
                suggestedName: suggestedName,
                sourceURL: sourceURL
            ) {
                return source
            }
        }
        return nil
    }

    private func valueForKey(_ key: String, in dictionary: [String: Any]) -> Any? {
        dictionary.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    private func valueForKeys(_ keys: [String], in dictionary: [String: Any]) -> Any? {
        keys.compactMap { valueForKey($0, in: dictionary) }.first
    }

    private func jsonString(_ value: Any?) -> String? {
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

    private func isLXScript(_ script: String) -> Bool {
        let value = script.lowercased()
        return value.contains("musicurl")
            || value.contains("music_url")
            || value.contains("globalthis.lx")
            || value.contains("lyric")
            || value.contains("getlyric")
            || value.contains("event_names")
            || value.contains("send(event_names")
            // Beans/LX exports also include scripts whose provider actions are
            // assembled through a generic request helper instead of exposing a
            // literal `musicUrl` key. They are still valid local sources.
            || value.contains("request(")
            || value.contains("module.exports")
            || value.contains("globalthis[")
            || value.contains("function ")
            || value.contains("=>")
    }

    private static func remoteScriptURL(in data: Data) -> URL? {
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }

        func validURL(_ value: String) -> URL? {
            guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme),
                  url.host != nil else { return nil }
            return url
        }

        if let direct = validURL(text) { return direct }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }

        func find(_ value: Any) -> URL? {
            if let dictionary = value as? [String: Any] {
                let preferredKeys = [
                    "scriptURL", "scriptUrl", "sourceURL", "sourceUrl",
                    "apiUrl", "apiURL", "url"
                ]
                for key in preferredKeys {
                    if let candidate = dictionary.first(where: {
                        $0.key.caseInsensitiveCompare(key) == .orderedSame
                    })?.value,
                       let string = candidate as? String,
                       let url = validURL(string) {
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

    private func normalizeVersion(_ value: String?) -> String {
        guard var result = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !result.isEmpty else { return "" }
        while result.first == ":" || result.first == "=" {
            result.removeFirst()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    private func sourceFromHeader(_ raw: String, suggestedName: String, sourceURL: String?) -> Source {
        func value(_ key: String) -> String {
            for line in raw.components(separatedBy: .newlines) {
                guard let range = line.range(of: "@\(key)", options: .caseInsensitive) else { continue }
                let suffix = line[range.upperBound...]
                if let first = suffix.first,
                   !first.isWhitespace, first != ":", first != "=" {
                    continue
                }
                var result = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
                if result.first == ":" || result.first == "=" {
                    result.removeFirst()
                    result = result.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if !result.isEmpty { return normalizeVersion(result) }
            }
            return ""
        }

        let name = value("name")
        let fallbackName = suggestedName.replacingOccurrences(
            of: ".js", with: "", options: .caseInsensitive
        )
        return Source(
            id: UUID().uuidString,
            name: name.isEmpty ? fallbackName : name,
            description: value("description"),
            version: value("version"),
            author: value("author"),
            homepage: value("homepage"),
            script: raw,
            sourceURL: sourceURL
        )
    }

    private func persist() {
        // build130：未加载态绝不落盘（空数组会覆盖
        // 已存音源）；变更入口均已 ensureLoaded，
        // 这里是最后一道保险。
        guard isLoaded else { return }
        try? FileManager.default.createDirectory(at: Self.directoryURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(sources) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
        persistEnabled()
    }

    private func persistEnabled() {
        UserDefaults.standard.set(enabledIDs, forKey: Self.enabledKey)
    }

    private nonisolated static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
    }

    private nonisolated static var fileURL: URL {
        directoryURL.appendingPathComponent("lx-sources.json")
    }
}
#endif

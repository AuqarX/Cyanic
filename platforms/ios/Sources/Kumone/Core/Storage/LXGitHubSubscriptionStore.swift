#if os(iOS)
import Foundation
import Observation

/// GitHub repositories the user subscribes to for LX source
/// scripts. A sync lists the repository's `.js` files through
/// GitHubFetchService (direct/proxy/jsDelivr channels), downloads
/// the ones that look like LX sources, and applies them through
/// CodaChainCustomSourceStore: known sources update in place,
/// new ones join enabled. (Cyanic-only feature — Coda has no
/// repository subscriptions — kept on the new store's upsert.)
///
/// The type and the members the app shell touches are public:
/// KumoneIOSApp (background-task registration, foreground
/// auto-update) lives in another module and cannot see
/// KumoneCore internals.
@MainActor
@Observable
public final class LXGitHubSubscriptionStore {
    struct Subscription: Codable, Identifiable, Hashable {
        var id: String
        var owner: String
        var repo: String
        var branch: String
        var isEnabled: Bool
        var addedAt: Date
        var lastCheckedAt: Date?
        var lastResultSummary: String?

        var displayName: String { "\(owner)/\(repo)" }
    }

    /// A newer script exists in a repository but has not been
    /// applied (the subscription is off, or applying failed).
    struct PendingUpdate: Equatable {
        let sourceID: String
        let sourceName: String
        let newVersion: String
        let scriptURL: String
    }

    public struct SyncSummary {
        var added = 0
        var updated = 0
        var unchanged = 0
        var failed = 0
        var failures: [String] = []

        var toastText: String {
            "同步完成：新增 \(added) · 更新 \(updated) · 无变化 \(unchanged) · 失败 \(failed)"
        }
    }

    public static let shared = LXGitHubSubscriptionStore()
    static let maximumScriptsPerRepository = 50
    static let maximumScriptBytes = 5 * 1024 * 1024
    static let autoUpdateInterval: TimeInterval = 24 * 60 * 60

    private static let autoUpdateKey = "cyanic.githubSourceAutoUpdate"
    private static let lastAutoCheckKey = "cyanic.githubSourceLastAutoCheck"

    private(set) var subscriptions: [Subscription] = []
    private(set) var isSyncing = false
    private(set) var syncStatusText: String?
    private(set) var pendingUpdates: [String: PendingUpdate] = [:]

    public var autoUpdateEnabled: Bool {
        didSet { UserDefaults.standard.set(autoUpdateEnabled, forKey: Self.autoUpdateKey) }
    }

    private var lastAutoCheckAt: Date? {
        get { UserDefaults.standard.object(forKey: Self.lastAutoCheckKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.lastAutoCheckKey) }
    }

    private init() {
        autoUpdateEnabled = UserDefaults.standard.bool(forKey: Self.autoUpdateKey)
        if FileManager.default.fileExists(atPath: Self.fileURL.path) {
            if let data = try? Data(contentsOf: Self.fileURL),
               let stored = try? JSONDecoder().decode([Subscription].self, from: data) {
                subscriptions = stored
            }
        } else {
            // First run: the repository the bundled helloworld
            // source comes from, enabled. Once the file exists the
            // user's own list (even an empty one) is authoritative.
            subscriptions = [Subscription(
                id: UUID().uuidString, owner: "pdone", repo: "lx-music-source",
                branch: "main", isEnabled: true, addedAt: Date(),
                lastCheckedAt: nil, lastResultSummary: nil
            )]
            persist()
        }
    }

    // MARK: - Managing subscriptions

    /// Parses "owner/repo", a github.com URL (optionally with
    /// /tree/<branch>), or an SSH remote. Returns nil when the
    /// input does not name a repository.
    static func parseRepositoryInput(_ input: String) -> (owner: String, repo: String, branch: String)? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("git@github.com:") {
            text = String(text.dropFirst("git@github.com:".count))
        }
        if text.lowercased().hasPrefix("github.com/") {
            text = "https://" + text
        }
        if text.hasSuffix(".git") { text = String(text.dropLast(4)) }
        var branch = "main"
        if let url = URL(string: text), url.host?.lowercased() == "github.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            guard parts.count >= 2 else { return nil }
            if parts.count >= 4, parts[2] == "tree" {
                branch = parts[3]
            }
            return valid(owner: parts[0], repo: parts[1], branch: branch)
        }
        let parts = text.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        return valid(owner: parts[0], repo: parts[1], branch: branch)
    }

    private static func valid(owner: String, repo: String, branch: String) -> (owner: String, repo: String, branch: String)? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./"))
        func ok(_ value: String) -> Bool {
            !value.isEmpty && value.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
        guard ok(owner), ok(repo), ok(branch) else { return nil }
        return (owner, repo, branch)
    }

    /// Adds a subscription from free-form input. Returns an error
    /// message, or nil on success.
    func addSubscription(fromInput input: String) -> String? {
        guard let parsed = Self.parseRepositoryInput(input) else {
            return "无法识别仓库地址，请输入 owner/repo 或 GitHub 仓库链接"
        }
        let exists = subscriptions.contains {
            $0.owner.caseInsensitiveCompare(parsed.owner) == .orderedSame
                && $0.repo.caseInsensitiveCompare(parsed.repo) == .orderedSame
        }
        guard !exists else { return "该仓库已经订阅过了" }
        subscriptions.append(Subscription(
            id: UUID().uuidString, owner: parsed.owner, repo: parsed.repo,
            branch: parsed.branch, isEnabled: true, addedAt: Date(),
            lastCheckedAt: nil, lastResultSummary: nil
        ))
        persist()
        return nil
    }

    func setEnabled(_ id: String, enabled: Bool) {
        updateSubscription(id) { $0.isEnabled = enabled }
    }

    func removeSubscription(_ id: String) {
        subscriptions.removeAll { $0.id == id }
        persist()
    }

    private func updateSubscription(_ id: String, mutate: (inout Subscription) -> Void) {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else { return }
        mutate(&subscriptions[index])
        persist()
    }

    // MARK: - Sync

    @discardableResult
    public func syncNow() async -> SyncSummary {
        guard !isSyncing else { return SyncSummary() }
        isSyncing = true
        defer {
            isSyncing = false
            syncStatusText = nil
        }
        var summary = SyncSummary()
        for subscription in subscriptions where subscription.isEnabled {
            if Task.isCancelled { break }
            syncStatusText = "正在同步 \(subscription.displayName)…"
            var subSummary = SyncSummary()
            do {
                let list = try await GitHubFetchService.fetchGitHubFileList(
                    owner: subscription.owner, repo: subscription.repo, branch: subscription.branch
                )
                let candidates = list.paths
                    .filter { $0.lowercased().hasSuffix(".js") }
                    .prefix(Self.maximumScriptsPerRepository)
                for path in candidates {
                    if Task.isCancelled { break }
                    let delta = await applyCandidate(
                        path: path, subscription: subscription, branch: list.branch
                    )
                    subSummary.added += delta.added
                    subSummary.updated += delta.updated
                    subSummary.unchanged += delta.unchanged
                    subSummary.failed += delta.failed
                    subSummary.failures.append(contentsOf: delta.failures)
                }
                updateSubscription(subscription.id) {
                    $0.lastCheckedAt = Date()
                    $0.lastResultSummary = "新增 \(subSummary.added) · 更新 \(subSummary.updated) · 无变化 \(subSummary.unchanged) · 失败 \(subSummary.failed)"
                }
            } catch {
                subSummary.failed += 1
                subSummary.failures.append("\(subscription.displayName)：\(error.localizedDescription)")
                updateSubscription(subscription.id) {
                    $0.lastCheckedAt = Date()
                    $0.lastResultSummary = "同步失败：\(error.localizedDescription)"
                }
            }
            summary.added += subSummary.added
            summary.updated += subSummary.updated
            summary.unchanged += subSummary.unchanged
            summary.failed += subSummary.failed
            summary.failures.append(contentsOf: subSummary.failures)
        }
        lastAutoCheckAt = Date()
        DiagnosticLogStore.shared.append(
            level: summary.failed > 0 ? .warning : .info,
            category: "音源订阅",
            message: "GitHub 音源同步完成",
            detail: summary.toastText
                + (summary.failures.isEmpty ? "" : "\n" + summary.failures.joined(separator: "\n"))
        )
        return summary
    }

    private func applyCandidate(
        path: String,
        subscription: Subscription,
        branch: String
    ) async -> SyncSummary {
        var summary = SyncSummary()
        let canonical = GitHubFetchService.rawURLString(
            owner: subscription.owner, repo: subscription.repo, branch: branch, path: path
        )
        let script: String
        do {
            let data = try await GitHubFetchService.fetchGitHubFile(
                owner: subscription.owner, repo: subscription.repo, branch: branch, path: path
            )
            guard data.count <= Self.maximumScriptBytes else {
                summary.failed += 1
                summary.failures.append("\(path)：超过 5 MB，已跳过")
                return summary
            }
            guard let text = String(data: data, encoding: .utf8) else {
                summary.failed += 1
                summary.failures.append("\(path)：不是 UTF-8 文本")
                return summary
            }
            script = text
        } catch {
            summary.failed += 1
            summary.failures.append("\(path)：\(error.localizedDescription)")
            return summary
        }

        // Repositories carry build scripts and demos too; only
        // files that look like LX sources take part in the sync.
        let header = CodaChainCustomSourceStore.shared.parsedHeader(of: script)
        guard script.lowercased().contains("lx") || !header.name.isEmpty else { return summary }
        guard CodaChainCustomSourceStore.shared.isRecognizedLXScript(script) else {
            summary.failed += 1
            summary.failures.append("\(path)：不是可识别的 LX 音源")
            return summary
        }

        do {
            switch try CodaChainCustomSourceStore.shared.applySubscriptionScript(script: script, sourceURL: canonical) {
            case .added: summary.added += 1
            case .updated: summary.updated += 1
            case .unchanged: summary.unchanged += 1
            }
            if let matched = CodaChainCustomSourceStore.shared.source(matchingCanonicalURL: canonical, name: header.name) {
                pendingUpdates[matched.id] = nil
            }
        } catch {
            summary.failed += 1
            summary.failures.append("\(path)：\(error.localizedDescription)")
            if let matched = CodaChainCustomSourceStore.shared.source(matchingCanonicalURL: canonical, name: header.name),
               matched.script != script {
                pendingUpdates[matched.id] = PendingUpdate(
                    sourceID: matched.id, sourceName: matched.name,
                    newVersion: header.version, scriptURL: canonical
                )
            }
        }
        return summary
    }

    /// Checks repositories (including disabled subscriptions) for
    /// newer versions of already-installed sources, without
    /// applying them. Only files matching an installed source are
    /// downloaded. Runs when the user opens the source page.
    func checkPendingUpdates() async {
        guard !isSyncing else { return }
        let installed = CodaChainCustomSourceStore.shared.sources.compactMap { source -> (CodaChainCustomSource, String)? in
            guard let url = source.sourceURL else { return nil }
            return (source, GitHubFetchService.canonicalURLString(url))
        }
        guard !installed.isEmpty else { return }
        for subscription in subscriptions {
            let prefix = "https://raw.githubusercontent.com/\(subscription.owner)/\(subscription.repo)/"
            let mine = installed.filter { $0.1.hasPrefix(prefix) }
            guard !mine.isEmpty else { continue }
            for (source, canonical) in mine {
                guard let url = URL(string: canonical),
                      let ref = GitHubFetchService.rawRef(from: url) else { continue }
                guard let data = try? await GitHubFetchService.fetchGitHubFile(
                    owner: ref.owner, repo: ref.repo, branch: ref.branch, path: ref.path
                ), data.count <= Self.maximumScriptBytes,
                   let script = String(data: data, encoding: .utf8) else { continue }
                if script == source.script {
                    pendingUpdates[source.id] = nil
                } else {
                    // Surface the prompt either way: for an enabled
                    // subscription the next sync would apply it, but
                    // the user can pull it immediately from here.
                    let header = CodaChainCustomSourceStore.shared.parsedHeader(of: script)
                    pendingUpdates[source.id] = PendingUpdate(
                        sourceID: source.id, sourceName: source.name,
                        newVersion: header.version, scriptURL: canonical
                    )
                }
            }
        }
    }

    /// Applies the pending update (or a plain re-download) for one
    /// source. Throws with a readable reason on failure.
    func updateSingleSource(sourceID: String) async throws {
        guard let source = CodaChainCustomSourceStore.shared.sources.first(where: { $0.id == sourceID }) else {
            throw CodaChainCustomSourceStore.ImportError.notScript
        }
        if let pending = pendingUpdates[sourceID] {
            guard let pendingURL = URL(string: pending.scriptURL) else {
                throw CodaChainCustomSourceStore.ImportError.invalidURL
            }
            let data = try await GitHubFetchService.fetch(url: pendingURL)
            guard data.count <= Self.maximumScriptBytes,
                  let script = String(data: data, encoding: .utf8) else {
                throw CodaChainCustomSourceStore.ImportError.tooLarge
            }
            _ = try CodaChainCustomSourceStore.shared.applySubscriptionScript(script: script, sourceURL: pending.scriptURL)
            pendingUpdates[sourceID] = nil
        } else {
            try await CodaChainCustomSourceStore.shared.redownload(source)
        }
    }

    /// Foreground/background auto-update entry point: syncs when
    /// auto-update is on and the last check is at least 24h old.
    public func autoUpdateIfNeeded() async {
        guard autoUpdateEnabled, !isSyncing else { return }
        if let last = lastAutoCheckAt,
           Date().timeIntervalSince(last) < Self.autoUpdateInterval {
            return
        }
        _ = await syncNow()
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: Self.directoryURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(subscriptions) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    private static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
    }

    private static var fileURL: URL {
        directoryURL.appendingPathComponent("lx-github-subscriptions.json")
    }
}
#endif

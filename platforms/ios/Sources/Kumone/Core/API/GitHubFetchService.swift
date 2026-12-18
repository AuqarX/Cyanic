#if os(iOS)
import Foundation

/// Downloads LX source scripts for online import and re-download
/// through a chain of channels so users in mainland China can
/// fetch GitHub-hosted scripts without a VPN: the link as given,
/// the raw GitHub host, then public GitHub proxies and the
/// jsDelivr CDN. Every channel is tried in order with an 8-second
/// timeout; the first 2xx non-empty response wins and the winning
/// channel is written to the diagnostic log.
enum GitHubFetchService {
    struct FetchError: LocalizedError {
        let summary: String
        var errorDescription: String? { summary }
    }

    struct RawRef: Equatable {
        let owner: String
        let repo: String
        let branch: String
        let path: String
    }

    private struct Channel {
        let name: String
        let url: URL
    }

    private static let proxyHosts: Set<String> = [
        "gh-proxy.org", "ghproxy.net", "mirror.ghproxy.com",
        "hub.gitmirror.com", "gh-proxy.com", "ghproxy.com",
        "ghfast.top", "ghps.cc", "gh.llkk.cc", "ghproxy.cc", "gh-proxy.net"
    ]
    private static let embeddedMarkers = [
        "raw.githubusercontent.com/", "api.github.com/", "github.com/"
    ]

    // MARK: - Canonicalisation

    /// Strips known proxy wrappers and normalises GitHub web/raw/
    /// jsDelivr links to the canonical `raw.githubusercontent.com`
    /// URL (API links keep their `api.github.com` form). Non-GitHub
    /// links are returned unchanged.
    static func canonicalize(_ url: URL) -> URL {
        let host = url.host?.lowercased() ?? ""
        if proxyHosts.contains(host) || host.hasSuffix(".ghproxy.com") {
            let absolute = url.absoluteString
            for marker in embeddedMarkers {
                if let range = absolute.range(of: marker),
                   let canonical = URL(string: "https://" + String(absolute[range.lowerBound...])) {
                    return canonicalize(canonical)
                }
            }
        }
        if host == "cdn.jsdelivr.net", let ref = jsDelivrRef(from: url) {
            return rawURL(ref)
        }
        if let ref = rawRef(from: url) {
            return rawURL(ref)
        }
        return url
    }

    static func rawRef(from url: URL) -> RawRef? {
        let host = url.host?.lowercased() ?? ""
        let parts = url.pathComponents.filter { $0 != "/" }
        if host == "raw.githubusercontent.com", parts.count >= 4 {
            return RawRef(owner: parts[0], repo: parts[1], branch: parts[2],
                          path: parts.dropFirst(3).joined(separator: "/"))
        }
        if host == "github.com", parts.count >= 5,
           (parts[2] == "raw" || parts[2] == "blob") {
            return RawRef(owner: parts[0], repo: parts[1], branch: parts[3],
                          path: parts.dropFirst(4).joined(separator: "/"))
        }
        return nil
    }

    private static func jsDelivrRef(from url: URL) -> RawRef? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4, parts[0] == "gh",
              let at = parts[2].firstIndex(of: "@") else { return nil }
        let repo = String(parts[2][..<at])
        let branch = String(parts[2][parts[2].index(after: at)...])
        let path = parts.dropFirst(3).joined(separator: "/")
        guard !repo.isEmpty, !branch.isEmpty, !path.isEmpty else { return nil }
        return RawRef(owner: parts[1], repo: repo, branch: branch, path: path)
    }

    private static func encodedSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? segment
    }

    static func rawURL(_ ref: RawRef) -> URL {
        let encodedPath = ref.path
            .split(separator: "/")
            .map { encodedSegment(String($0)) }
            .joined(separator: "/")
        let string = "https://raw.githubusercontent.com/\(encodedSegment(ref.owner))/\(encodedSegment(ref.repo))/\(encodedSegment(ref.branch))/\(encodedPath)"
        // Every component is percent-encoded above, so this cannot
        // fail in practice; the fallback keeps it non-crashing.
        return URL(string: string) ?? URL(string: "https://raw.githubusercontent.com/")!
    }

    private static func jsDelivrURL(_ ref: RawRef) -> URL {
        let encodedPath = ref.path
            .split(separator: "/")
            .map { encodedSegment(String($0)) }
            .joined(separator: "/")
        let string = "https://cdn.jsdelivr.net/gh/\(encodedSegment(ref.owner))/\(encodedSegment(ref.repo))@\(encodedSegment(ref.branch))/\(encodedPath)"
        return URL(string: string) ?? URL(string: "https://cdn.jsdelivr.net/")!
    }

    // MARK: - Fetching

    private static func channels(for url: URL) -> [Channel] {
        let canonical = canonicalize(url)
        var list = [Channel(name: "原链接", url: url)]
        func proxy(_ name: String, host: String) {
            // canonical.absoluteString is already percent-encoded,
            // so the wrapped URL is valid; skip defensively if not.
            if let wrapped = URL(string: "https://\(host)/\(canonical.absoluteString)") {
                list.append(Channel(name: name, url: wrapped))
            }
        }
        if let ref = rawRef(from: canonical) {
            list.append(Channel(name: "GitHub 直连", url: rawURL(ref)))
            proxy("gh-proxy.org", host: "gh-proxy.org")
            list.append(Channel(name: "jsDelivr", url: jsDelivrURL(ref)))
            proxy("ghproxy.net", host: "ghproxy.net")
            proxy("hub.gitmirror.com", host: "hub.gitmirror.com")
        } else if (canonical.host?.lowercased() ?? "") == "api.github.com" {
            list.append(Channel(name: "GitHub API 直连", url: canonical))
            proxy("gh-proxy.org", host: "gh-proxy.org")
        }
        var seen = Set<String>()
        return list.filter { seen.insert($0.url.absoluteString).inserted }
    }

    /// Tries every channel for the URL in order. Non-GitHub links
    /// only ever use the link as given.
    static func fetch(url: URL) async throws -> Data {
        var failures: [String] = []
        for channel in channels(for: url) {
            let started = Date()
            do {
                // 后台会话抓取（Coda 借鉴 #5）：插件源
                // 更新走 background URLSession，App 被
                // 杀后系统续传、完成落结果区，下次同步
                // 命中；通道顺序与失败语义不变。通道
                // 8 秒预算以任务组超时实现（后台任务
                // 本身继续，迟到结果仍入结果区）。
                let data = try await withThrowingTaskGroup(of: Data.self) { group in
                    group.addTask {
                        try await BackgroundDownloadService.shared.fetchFile(url: channel.url)
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(8))
                        throw FetchError(summary: "通道超时")
                    }
                    guard let result = try await group.next() else {
                        throw FetchError(summary: "通道超时")
                    }
                    group.cancelAll()
                    return result
                }
                guard !data.isEmpty else {
                    failures.append("\(channel.name)：返回为空")
                    continue
                }
                let elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
                await MainActor.run {
                    DiagnosticLogStore.shared.append(
                        level: .info, category: "音源下载",
                        message: "下载成功（\(channel.name)）",
                        detail: "地址：\(url.absoluteString)\n通道：\(channel.name)\n耗时：\(elapsedMs) ms\n大小：\(data.count) 字节", runCategory: .source)
                }
                return data
            } catch {
                failures.append("\(channel.name)：\(error.localizedDescription)")
            }
        }
        throw FetchError(summary: "下载失败，已尝试 \(failures.count) 个通道：\n"
            + failures.map { "· \($0)" }.joined(separator: "\n"))
    }

}
#endif

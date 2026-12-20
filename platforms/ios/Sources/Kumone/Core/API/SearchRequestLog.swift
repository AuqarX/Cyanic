import Foundation

/// One diagnostics line per search request — platform, keyword, type,
/// elapsed time, outcome code, cache/coalesce state, rate-limit gate
/// wait and attempt number — in the same `DiagnosticLogStore` shape
/// as `LXCatalogService.logSection`, so a 405 burst can be replayed
/// from the in-app log instead of guessed at.
///
/// Stage 4: migrated out of NeteaseAPI; `outcomeCode` maps the
/// plugin-era error shapes (`PluginError` codes,
/// `PluginPlatformError`, `LXCatalogError`, `URLError`).
enum SearchRequestLog {
    static func log(platform: String, keyword: String, type: String,
                    elapsedMS: Int, outcome: String, cacheState: String,
                    gateWaitMS: Int, attempt: Int) {
        let detail = "platform=\(platform) keyword=\(keyword) type=\(type) "
            + "elapsed=\(elapsedMS)ms code=\(outcome) cache=\(cacheState) "
            + "gateWait=\(gateWaitMS)ms attempt=\(attempt)"
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: outcome == "200" ? .info : .warning,
                category: "搜索",
                message: "搜索请求",
                detail: detail, runCategory: .network)
        }
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        return Int(components.seconds) * 1_000
            + Int(components.attoseconds / 1_000_000_000_000_000)
    }

    static func outcomeCode(for error: Error) -> String {
        switch error {
        case let pluginError as PluginError:
            // 插件业务码原样记录：网易云限流码 405 记
            // "405"，与搜索 UI 退避口径一致。
            return pluginError.code == "405" ? "405" : "plugin-\(pluginError.code)"
        case let platformError as PluginPlatformError:
            switch platformError {
            case .unsupported: return "unsupported"
            case .notFound: return "not-found"
            case .authRequired: return "auth-required"
            case .membershipRequired: return "membership-required"
            case .malformed: return "malformed"
            }
        case LXCatalogError.rateLimited:
            return "405"
        case LXCatalogError.platformUnavailable:
            return "plugin-unavailable"
        case LXCatalogError.unavailable:
            return "unavailable"
        case LXCatalogError.invalidResponse:
            return "invalid"
        case LXCatalogError.unsupported:
            return "unsupported"
        case is CancellationError:
            return "cancelled"
        case let urlError as URLError:
            return "url-\(urlError.code.rawValue)"
        default:
            return String(describing: type(of: error))
        }
    }
}

import Foundation

/// Host-direct NetEase account reads the plugin cannot
/// supply (fix211 account detail redesign):
///
/// - Followers list: the NetEase plugin's capability
///   surface carries no followers read (only the profile
///   count), so the account detail page reads the
///   official `/api/user/getfolloweds/{uid}` route
///   directly, over the same eapi/weapi dual transport
///   and cookie jar as the comment-like writer
///   (`NeteaseCommentLike.readJSON`). Display only: no
///   follow/unfollow writes.
/// - Cumulative listen time: the official
///   `/api/content/activity/listen/data/total` read
///   (the listen-data ledger the NCBL reporter feeds).
///   The plugin profile carries only the song count.
///
/// Both reads are user-initiated and low-frequency: one
/// transport fallback on a device-risk rejection, then
/// the rejection surfaces as-is — never a retry loop.
/// Every response lands a diagnostic line naming the
/// keys that answered (never credential values), so a
/// device log can verify the field shapes on first run.
@MainActor
enum NeteaseAccountRelationsReader {

    struct FollowerEntry: Identifiable, Hashable {
        let id: Int
        let nickname: String
        let avatarURL: String?
        let signature: String?
    }

    struct FollowersPage {
        var entries: [FollowerEntry] = []
        /// Raw rows the response carried (before parsing
        /// skips), so the caller advances its offset by
        /// the server's paging unit, not the parsed count.
        var rawCount = 0
        /// Official follower total from the list response
        /// itself (`getcounts`), nil when the response
        /// carried no total field.
        var total: Int?
        var hasMore = false
    }

    enum ReadError: LocalizedError {
        case message(String)

        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    // MARK: - Followers

    /// One followers page (official `getfolloweds`).
    /// `offset` counts raw rows already consumed, the
    /// same paging the community route documents.
    static func followersPage(
        userID: Int, offset: Int, limit: Int = 30
    ) async throws -> FollowersPage {
        guard userID > 0 else {
            throw ReadError.message("网易云登录已过期")
        }
        let root: [String: Any]
        do {
            root = try await NeteaseCommentLike.readJSON(
                uri: "/api/user/getfolloweds/\(userID)",
                data: [
                    "userId": userID,
                    "time": "0",
                    "limit": limit,
                    "offset": offset,
                    "getcounts": "true",
                ],
                operation: "followers")
        } catch let error as NeteaseCommentLikeError {
            throw ReadError.message(readFailureText(error, subject: "粉丝列表"))
        }
        let rawRows = (root["followeds"] as? [[String: Any]]) ?? []
        var entries: [FollowerEntry] = []
        var seen = Set<Int>()
        for row in rawRows {
            guard let id = intValue(row["userId"]), id > 0,
                  seen.insert(id).inserted else { continue }
            let nickname = (row["nickname"] as? String) ?? ""
            entries.append(FollowerEntry(
                id: id,
                nickname: nickname.isEmpty ? "网易云用户" : nickname,
                avatarURL: (row["avatarUrl"] as? String)
                    ?? (row["avatar"] as? String),
                signature: (row["signature"] as? String)
                    .flatMap { $0.isEmpty ? nil : $0 }))
        }
        let totalField = ["size", "total", "count", "followedsCount"]
            .first { intValue(root[$0]) != nil }
        let total = totalField.flatMap { intValue(root[$0]) }
        let hasMore = !rawRows.isEmpty && rawRows.count >= limit
            && (total.map { offset + rawRows.count < $0 } ?? true)
        log(level: .info, message: "网易云粉丝列表读侧",
            detail: "offset=\(offset) rows=\(rawRows.count) parsed=\(entries.count) total=\(total.map(String.init) ?? "无") totalField=\(totalField ?? "无") hasMore=\(hasMore) keys=\(root.keys.sorted().prefix(16).joined(separator: ","))")
        return FollowersPage(
            entries: entries, rawCount: rawRows.count,
            total: total, hasMore: hasMore)
    }

    // MARK: - Cumulative listen time

    private static var cumulativeCache: (userID: Int, minutes: Int, at: Date)?

    /// Official cumulative listen minutes, cached for
    /// thirty minutes per account (the ledger settles
    /// slowly). Nil when the read failed or no field
    /// answered — the page renders 「—」, never a
    /// locally fabricated total.
    static func cumulativeListenMinutes(userID: Int, force: Bool = false) async -> Int? {
        guard userID > 0 else { return nil }
        if !force, let cached = cumulativeCache, cached.userID == userID,
           Date().timeIntervalSince(cached.at) < 30 * 60 {
            return cached.minutes
        }
        let root: [String: Any]
        do {
            root = try await NeteaseCommentLike.readJSON(
                uri: "/api/content/activity/listen/data/total",
                data: [:],
                operation: "listenTotal")
        } catch {
            log(level: .warning, message: "网易云累计时长读侧失败",
                detail: error.localizedDescription)
            return cumulativeCache?.userID == userID ? cumulativeCache?.minutes : nil
        }
        guard let found = cumulativeMinutes(in: root) else {
            log(level: .warning, message: "网易云累计时长读侧无字段",
                detail: "keys=\(root.keys.sorted().prefix(16).joined(separator: ",")) dataKeys=\(((root["data"] as? [String: Any])?.keys.sorted().prefix(16).joined(separator: ",")) ?? "无")")
            return nil
        }
        log(level: .info, message: "网易云累计时长读侧",
            detail: "field=\(found.field) unit=\(found.unit) minutes=\(found.minutes)")
        cumulativeCache = (userID, found.minutes, Date())
        return found.minutes
    }

    /// Tolerant cumulative-total extraction: the listen
    /// ledger answers total minutes (NCBL research,
    /// 2026-12-19), but the exact nesting was never
    /// device-verified, so the candidate keys are tried
    /// at the root and under `data`, seconds-named keys
    /// convert from seconds, and a plain total beyond
    /// any plausible minute count converts too. The
    /// diagnostic line names the winning field so the
    /// first device log settles the shape.
    private static func cumulativeMinutes(
        in root: [String: Any]
    ) -> (minutes: Int, field: String, unit: String)? {
        let scopes: [(prefix: String, dict: [String: Any])] = [
            ("", root),
            ("data.", (root["data"] as? [String: Any]) ?? [:]),
        ]
        let minuteKeys = [
            "totalMinutes", "minutes", "totalMinute", "minute",
        ]
        let secondKeys = [
            "totalSeconds", "seconds", "totalSecond", "second",
            "listenSeconds", "durationSeconds",
        ]
        let plainKeys = [
            "total", "totalTime", "listenTime", "duration",
            "totalDuration", "playTime", "accumulatedTime",
            "totalListenTime", "listenDuration",
        ]
        for scope in scopes {
            for key in minuteKeys {
                if let value = intValue(scope.dict[key]), value >= 0 {
                    return (value, scope.prefix + key, "分钟")
                }
            }
            for key in secondKeys {
                if let value = intValue(scope.dict[key]), value >= 0 {
                    return (value / 60, scope.prefix + key, "秒")
                }
            }
            for key in plainKeys {
                guard let value = intValue(scope.dict[key]), value >= 0 else { continue }
                // Beyond ~5.7 years of continuous listening
                // the figure cannot be minutes; treat it
                // as seconds rather than printing an
                // impossible hour count.
                if value > 3_000_000 {
                    return (value / 60, scope.prefix + key, "秒(量级判定)")
                }
                return (value, scope.prefix + key, "分钟")
            }
        }
        return nil
    }

    // MARK: - Helpers

    private static func readFailureText(
        _ error: NeteaseCommentLikeError, subject: String
    ) -> String {
        switch error {
        case .notLoggedIn:
            return "网易云登录已过期，请重新登录后查看"
        case .deviceRisk(let message):
            return message ?? "系统检测到设备安全风险，\(subject)暂时无法读取"
        case .rejected(let code, let message):
            return message ?? "\(subject)读取失败（\(code)）"
        case .uncertain(let detail):
            return detail
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string.trimmingCharacters(in: .whitespaces))
        default:
            return nil
        }
    }

    private static func log(
        level: DiagnosticLogStore.Level, message: String, detail: String
    ) {
        DiagnosticLogStore.shared.append(
            level: level, category: "网易云账号", message: message,
            detail: detail, runCategory: .network)
    }
}

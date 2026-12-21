import Foundation

/// Host read of the NetEase membership level (fix173).
///
/// The NetEase plugin's `getMembership` returns only the
/// tier name （黑胶VIP / 黑胶SVIP / 音乐包）; the official
/// badge carries a level suffix （壹…柒） driven by
/// `vipRights.redVipLevel`, which the plugin discards.
/// This reader asks the official endpoints through the
/// verified host eapi/weapi read transport
/// (`NeteaseCommentLike.readJSON`, fix211) with the
/// host-held session cookies and extracts the level plus
/// the official per-level badge `iconUrl`. Presentation
/// metadata only: catalogue, account and playback supply
/// stay plugin-only. Every leg lands a diagnostic line
/// with the raw membership fields (never credential
/// values) so a device log can name the field that
/// answered.
///
/// fix212: the original bespoke eapi leg signed the
/// digest over the bare path (no `/api` prefix, no
/// client header), which the server rejects — the level
/// never landed and the badge stayed on the generic
/// tier asset. The read now rides the same transport
/// the comment-like and relations reads use, whose
/// digest covers the `/api/...` URI.
@MainActor
enum NeteaseMembershipBadgeReader {

    struct Reading: Sendable {
        var level: Int?
        var iconURL: String?
        var tier: String?
        /// Raw fields for the diagnostic line (fix212):
        /// the account's `vipType` and `redVipLevel`
        /// exactly as the official response carried them.
        var vipType: Int?
        var rawRedVipLevel: Int?
    }

    private static var cached: (userID: Int, reading: Reading, at: Date)?

    /// Reads the level for `userID`, cached for six hours
    /// per account (membership levels move slowly).
    static func read(userID: Int) async -> Reading? {
        guard userID > 0 else { return nil }
        if let cached, cached.userID == userID,
           Date().timeIntervalSince(cached.at) < 6 * 3_600 {
            return cached.reading
        }
        var reading = Reading()
        if let info = try? await NeteaseCommentLike.readJSON(
            uri: "/api/music-vip-membership/client/vip/info",
            data: ["userId": userID], operation: "会员等级") {
            absorb(info, into: &reading, source: "vip/info")
        }
        if reading.level == nil, reading.iconURL == nil,
           let account = try? await NeteaseCommentLike.readJSON(
            uri: "/api/w/nuser/account/get",
            data: [:], operation: "会员等级") {
            absorb(account, into: &reading, source: "account/get")
        }
        log("网易云会员等级读侧",
            "vipType=\(reading.vipType.map(String.init) ?? "无") redVipLevel=\(reading.rawRedVipLevel.map(String.init) ?? "无") level=\(reading.level.map(String.init) ?? "无") iconUrl=\(reading.iconURL != nil) tier=\(reading.tier ?? "无")")
        guard reading.level != nil || reading.iconURL != nil else { return nil }
        cached = (userID, reading, Date())
        return reading
    }

    /// Pulls level / iconUrl / tier out of either response
    /// shape: vip/info nests products under `data`, the
    /// account response nests `vipRights` under `profile`.
    private static func absorb(_ root: [String: Any], into reading: inout Reading, source: String) {
        let data = (root["data"] as? [String: Any]) ?? root
        let profile = (root["profile"] as? [String: Any]) ?? [:]
        let account = (root["account"] as? [String: Any]) ?? [:]
        let rights = (profile["vipRights"] as? [String: Any])
            ?? (data["vipRights"] as? [String: Any])
            ?? [:]
        if reading.vipType == nil {
            reading.vipType = intValue(account["vipType"])
                ?? intValue(profile["vipType"])
                ?? intValue(data["vipType"])
        }
        if reading.rawRedVipLevel == nil {
            reading.rawRedVipLevel = intValue(rights["redVipLevel"])
                ?? intValue(data["redVipLevel"])
        }
        if reading.level == nil {
            reading.level = reading.rawRedVipLevel
        }
        log("\(source) 响应字段",
            "code=\(intValue(root["code"]).map(String.init) ?? "无") vipType=\(reading.vipType.map(String.init) ?? "无") redVipLevel=\(reading.rawRedVipLevel.map(String.init) ?? "无") 键=\(root.keys.sorted().prefix(16).joined(separator: ","))")
        for (key, tier) in [("redplus", "黑胶SVIP"), ("associator", "黑胶VIP")] {
            let product = (rights[key] as? [String: Any])
                ?? (data[key] as? [String: Any])
            guard let product else { continue }
            if reading.level == nil {
                reading.level = intValue(product["vipLevel"])
                    ?? intValue(product["level"])
                    ?? intValue(product["redVipLevel"])
            }
            if reading.iconURL == nil {
                let icon = (product["iconUrl"] as? String)
                    ?? (product["iconURL"] as? String)
                if let icon, !icon.isEmpty {
                    reading.iconURL = icon
                    reading.tier = tier
                }
            }
            log("\(source) \(key) 字段",
                "vipLevel=\(intValue(product["vipLevel"]).map(String.init) ?? "无") iconUrl=\(reading.iconURL != nil) 键=\(product.keys.sorted().prefix(16).joined(separator: ","))")
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber: return number.intValue
        case let string as String: return Int(string.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    private static func log(_ message: String, _ detail: String) {
        DiagnosticLogStore.shared.append(
            level: .info, category: "网易云会员", message: message,
            detail: detail, runCategory: .network)
    }
}

import Foundation
import CryptoKit

/// Host read of the NetEase membership level (fix173).
///
/// The NetEase plugin's `getMembership` returns only the
/// tier name （黑胶VIP / 黑胶SVIP / 音乐包）; the official
/// badge carries a level suffix （壹…柒） driven by
/// `vipRights.redVipLevel`, which the plugin discards.
/// This reader asks the official eapi endpoints with the
/// host-held session cookies (the same cookie jar the
/// NCBL reporter uses) and extracts the level plus the
/// official per-level badge `iconUrl`. Presentation
/// metadata only: catalogue, account and playback supply
/// stay plugin-only. Every leg lands a diagnostic line
/// with response key names (never credential values) so
/// a device log can name the field that answered.
@MainActor
enum NeteaseMembershipBadgeReader {

    struct Reading: Sendable {
        var level: Int?
        var iconURL: String?
        var tier: String?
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
        if let info = await eapi(
            path: "/music-vip-membership/client/vip/info",
            params: ["userId": String(userID)]) {
            absorb(info, into: &reading, source: "vip/info")
        }
        if reading.level == nil, reading.iconURL == nil,
           let account = await eapi(path: "/w/nuser/account/get", params: [:]) {
            absorb(account, into: &reading, source: "account/get")
        }
        log("网易云会员等级读侧",
            "level=\(reading.level.map(String.init) ?? "无") iconUrl=\(reading.iconURL != nil) tier=\(reading.tier ?? "无")")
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
        let rights = (profile["vipRights"] as? [String: Any])
            ?? (data["vipRights"] as? [String: Any])
            ?? [:]
        if reading.level == nil {
            reading.level = intValue(rights["redVipLevel"])
                ?? intValue(data["redVipLevel"])
        }
        for (key, tier) in [("redplus", "黑胶SVIP"), ("associator", "黑胶VIP")] {
            let product = (rights[key] as? [String: Any])
                ?? (data[key] as? [String: Any])
            guard let product else { continue }
            if reading.level == nil {
                reading.level = intValue(product["vipLevel"])
                    ?? intValue(product["level"])
                    ?? intValue(product["redVipLevel"])
            }
            if reading.iconURL == nil,
               let icon = product["iconUrl"] as? String, !icon.isEmpty {
                reading.iconURL = icon
                reading.tier = tier
            }
            log("\(source) \(key) 字段",
                "键=\(product.keys.sorted().prefix(16).joined(separator: ","))")
        }
    }

    // MARK: - eapi transport

    private static func eapi(path: String, params: [String: String]) async -> [String: Any]? {
        guard let pairs = NeteaseCookieJar.shared.desktopCookiePairs() else {
            log("网易云会员等级读侧跳过", "无登录凭证")
            return nil
        }
        let jsonData = (try? JSONSerialization.data(withJSONObject: params)) ?? Data()
        let json = String(decoding: jsonData, as: UTF8.self)
        let digest = md5Hex("nobody" + path + "use" + json + "md5forencrypt")
        let text = path + "-36cd479b6b5-" + json + "-36cd479b6b5-" + digest
        guard let cipher = try? PluginCrypto.cipher(
                Data(text.utf8),
                PluginCrypto.CipherOptions(
                    algorithm: "aes", mode: "ecb", encrypt: true,
                    key: Data("e82ckenh8dichen8".utf8), iv: Data(), padding: true))
        else {
            log("网易云会员等级读侧失败", "\(path) 本地加密失败")
            return nil
        }
        let hex = cipher.map { String(format: "%02X", $0) }.joined()
        guard let url = URL(string: "https://interface.music.163.com/eapi" + path) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(NeteaseCookieJar.DesktopProfile.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(
            pairs.map { "\($0.key)=\($0.value)" }.joined(separator: "; "),
            forHTTPHeaderField: "Cookie")
        request.httpBody = Data("params=\(hex)".utf8)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard status == 200, let root else {
                log("网易云会员等级读侧失败", "\(path) HTTP \(status)")
                return nil
            }
            log("网易云会员等级读侧响应",
                "\(path) code=\(intValue(root["code"]).map(String.init) ?? "无") 键=\(root.keys.sorted().prefix(16).joined(separator: ","))")
            return root
        } catch {
            log("网易云会员等级读侧失败", "\(path) 网络请求失败")
            return nil
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber: return number.intValue
        case let string as String: return Int(string.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    private static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func log(_ message: String, _ detail: String) {
        DiagnosticLogStore.shared.append(
            level: .info, category: "网易云会员", message: message,
            detail: detail, runCategory: .network)
    }
}

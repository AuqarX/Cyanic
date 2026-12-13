import Foundation

/// Signs in with the cookie captured from the Qishui app QR flow, then
/// checks it against `/luna/pc/me`.
@MainActor
final class QishuiAuthService {
    static let shared = QishuiAuthService()

    private init() {}

    func signIn(cookie: String) async throws -> QishuiProfile {
        let filtered = QishuiProtocol.accountCookie(cookie)
        guard QishuiProtocol.sessionID(from: filtered) != nil else {
            throw QishuiError(.authRequired, "没有读取到汽水登录状态，请先完成扫码")
        }
        let profile = try await profile(cookie: filtered)
        let credential = QishuiCredential(cookie: filtered, userId: profile.id,
                                          nickname: profile.nickname, avatarURL: profile.avatarURL,
                                          isVIP: profile.isVIP)
        QishuiSessionStore.shared.apply(credential: credential, profile: profile)
        return profile
    }

    /// Re-reads the stored account. An auth failure means the cookie is dead.
    func refresh() async throws -> QishuiProfile {
        guard let credential = QishuiSessionStore.shared.credential, credential.isValid else {
            throw QishuiError(.authRequired, "请先登录汽水音乐")
        }
        let profile = try await profile(cookie: credential.accountCookie)
        QishuiSessionStore.shared.apply(credential: credential, profile: profile)
        return profile
    }

    private func profile(cookie: String) async throws -> QishuiProfile {
        let root = try await QishuiClient.shared.get(path: "/luna/pc/me",
                                                     extras: ["aid": QishuiProtocol.aid],
                                                     cookie: cookie)
        let info = (root["my_info"] as? [String: Any])
            ?? (root["user"] as? [String: Any])
            ?? ((root["data"] as? [String: Any])?["my_info"] as? [String: Any])
            ?? [:]
        guard let id = QishuiFields.text(info["user_id"] ?? info["uid"] ?? info["id"]), !id.isEmpty else {
            throw QishuiError(.authRequired, "汽水登录已失效，请重新登录")
        }
        // 汽水的头像字段在不同端/不同账号上叫法不一样：网页给 avatar_url，
        // 抖音系资料给 avatar_larger / medium_avatar_url / url_avatar（图片对象）。
        let avatarKeys = [
            "avatar_larger", "avatar_large", "avatar_medium", "medium_avatar_url",
            "avatar_thumb", "thumb_avatar_url", "avatar_url", "url_avatar", "avatar",
        ]
        var avatar: String?
        for key in avatarKeys {
            if let value = QishuiFields.imageURL(info[key]) {
                avatar = value
                break
            }
        }
        if avatar == nil {
            for nestedKey in ["user_info", "account_info", "account"] {
                guard let nested = info[nestedKey] as? [String: Any] else { continue }
                for key in avatarKeys {
                    if let value = QishuiFields.imageURL(nested[key]) {
                        avatar = value
                        break
                    }
                }
                if avatar != nil { break }
            }
        }
        if let avatar {
            DiagnosticLogStore.shared.append(
                level: .info, category: "汽水登录",
                message: "已读取汽水头像地址", detail: avatar
            )
        } else {
            DiagnosticLogStore.shared.append(
                level: .warning, category: "汽水登录",
                message: "个人信息里没有可用的头像地址",
                detail: "my_info 字段：\(info.keys.sorted().joined(separator: ","))"
            )
        }
        return QishuiProfile(
            id: id,
            nickname: QishuiFields.text(info["nickname"] ?? info["name"]) ?? "",
            avatarURL: avatar,
            isVIP: QishuiFields.bool(info["is_vip"] ?? info["vip"]),
            follows: Self.count(in: info, keys: ["following_count", "follow_count",
                                                 "following", "follows", "follow_num",
                                                 "following_num"]),
            fans: Self.count(in: info, keys: ["follower_count", "fans_count", "fans",
                                              "follower", "fans_num", "follower_num"])
        )
    }

    /// Follow/follower counts live on my_info itself or one level down
    /// in the nested account objects, depending on the endpoint shape.
    private static func count(in info: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = QishuiFields.int(info[key]) { return value }
        }
        for nestedKey in ["user_info", "account_info", "account"] {
            guard let nested = info[nestedKey] as? [String: Any] else { continue }
            for key in keys {
                if let value = QishuiFields.int(nested[key]) { return value }
            }
        }
        return nil
    }
}

import Foundation
import Security

enum ProviderSessionSupport {
    /// QQ session keychain service (single source of truth for
    /// `QQMusicSessionStore` and `PluginAccountBridge`).
    static let qqKeychainService = "com.moumusic.qqmusic.session"

    static func normalizedCookie(_ rawCookie: String) -> String {
        var value = rawCookie.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = value.range(of: "cookie:", options: [.caseInsensitive, .anchored]) {
            value.removeSubrange(range)
        }
        value = value.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        return value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func looksLikeCookie(_ value: String) -> Bool {
        guard value.count <= 32_000, value.contains("=") else { return false }
        return value.split(separator: ";").contains {
            $0.split(separator: "=", maxSplits: 1).count == 2
        }
    }

    static func readCookie(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "cookie",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    static func writeCookie(_ cookie: String, service: String) throws {
        let data = Data(cookie.utf8)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "cookie",
        ]
        var attributes: [String: Any] = [kSecValueData as String: data]
#if os(iOS)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
#endif
        let status = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = base
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw SessionError.storageFailed }
        } else if status != errSecSuccess {
            throw SessionError.storageFailed
        }
    }

    static func deleteCookie(service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "cookie",
        ]
        SecItemDelete(query as CFDictionary)
    }

    enum SessionError: LocalizedError {
        case storageFailed
        var errorDescription: String? { "无法安全保存登录状态，请稍后重试" }
    }

    // MARK: - QQ credential completeness (stage 4: moved from the deleted QQ API client)

    /// Credential completeness snapshot for logs. Presence only —
    /// values are never logged or returned. Pure cookie parsing;
    /// renewal decisions live in the QQ plugin's
    /// `auth@1.refreshSession`, this only feeds the login journal.
    struct CredentialCompleteness: Sendable {
        let hasMusicKey: Bool
        let hasSKey: Bool
        let hasPSKey: Bool
        let hasRefreshMaterial: Bool
        let missingWebKeys: [String]

        var logDetail: String {
            "hasMusicKey=\(hasMusicKey ? "1" : "0") hasSkey=\(hasSKey ? "1" : "0") hasPSkey=\(hasPSKey ? "1" : "0") hasRefresh=\(hasRefreshMaterial ? "1" : "0") missingWebKeys=\(missingWebKeys.joined(separator: ","))"
        }
    }

    static func qqCredentialCompleteness(cookie: String) -> CredentialCompleteness {
        let fields = qqCookieFields(cookie)
        func present(_ keys: [String]) -> Bool {
            keys.contains { !(fields[$0] ?? "").isEmpty }
        }
        let webKeys = ["uin", "p_uin", "p_skey", "skey", "pt4_token", "qm_keyst", "qqmusic_key", "musickey", "tmeLoginType"]
        return CredentialCompleteness(
            hasMusicKey: present(["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"]),
            hasSKey: present(["skey"]),
            hasPSKey: present(["p_skey"]),
            hasRefreshMaterial: present(["refresh_token", "refresh_key", "psrf_qqrefresh_token", "wxrefresh_token"]),
            missingWebKeys: webKeys.filter { (fields[$0] ?? "").isEmpty })
    }

    private static func qqCookieFields(_ cookie: String) -> [String: String] {
        cookie.split(separator: ";").reduce(into: [String: String]()) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { return }
            result[pair[0].trimmingCharacters(in: .whitespaces)] = pair[1]
        }
    }
}

import Foundation
import CommonCrypto
import CryptoKit
import Security

/// NetEase Cloud Music request encryption (weapi / eapi).
///
/// weapi: two rounds of AES-128-CBC over the JSON payload — first with a preset
/// key, then with a per-request random secret key. The secret key is reversed,
/// zero-padded to the RSA block size and encrypted with NetEase's 1024-bit
/// public key (raw RSA, no padding scheme), hex-encoded as `encSecKey`.
/// This mirrors the reference implementation's per-request key generation;
/// a fixed precomputed key pair is kept only as a fallback if RSA setup
/// ever fails, so a crypto hiccup cannot take down every request.
///
/// eapi: AES-128-ECB over "url + payload + md5 digest" with a fixed key, hex output.
enum NeteaseCrypto {
    private static let weapiPresetKey = "0CoJUm6Qyw8W8jud"
    private static let weapiIV = "0102030405060708"
    private static let eapiKey = "e82ckenh8dichen8"

    /// SubjectPublicKeyInfo (base64) of NetEase's weapi RSA public key.
    private static let weapiPublicKeySPKI =
        "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB"

    // Fallback key pair, used only when dynamic RSA encryption is unavailable.
    private static let fallbackSecretKey = "kumone2026abcDEF"
    private static let fallbackEncSecKey =
        "38cef2efdbcc1cfd6a44d81620dae5d23091f50ef27e01a1b1bb7e998e0fde2d" +
        "7ab6002a9e79a3c195f661cbde80e21e6245997b11b54d28407115822f95d447" +
        "7cc06b5a77de46fab6568410abf1229abef81b4c8588f386149010d190bb0b04" +
        "f064be330bd877a4d4b99514febbdb4335b10744b13d9f7ee24d314d6e62cdc9"

    /// Encrypts a JSON payload for a `/weapi/...` endpoint.
    /// Returns the form body fields.
    static func weapi(payload: Data) -> [String: String] {
        let secretKey = makeSecretKey()
        let encSecKey = rsaEncrypt(secret: secretKey) ?? fallbackEncSecKey
        let effectiveSecret = encSecKey == fallbackEncSecKey ? fallbackSecretKey : secretKey
        let first = aes128(payload, key: weapiPresetKey, cbcIV: weapiIV).base64EncodedData()
        let second = aes128(first, key: effectiveSecret, cbcIV: weapiIV).base64EncodedString()
        return ["params": second, "encSecKey": encSecKey]
    }

    /// Encrypts a JSON payload for an `/eapi/...` endpoint.
    /// - Parameter apiPath: the internal API path, e.g. "/api/song/enhance/player/url/v1"
    static func eapi(apiPath: String, payload: Data) -> [String: String] {
        let text = String(decoding: payload, as: UTF8.self)
        let message = "nobody\(apiPath)use\(text)md5forencrypt"
        let digest = Insecure.MD5.hash(data: Data(message.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let data = "\(apiPath)-36cd479b6b5-\(text)-36cd479b6b5-\(digest)"
        let encrypted = aes128(Data(data.utf8), key: eapiKey, cbcIV: nil)
        return ["params": encrypted.map { String(format: "%02X", $0) }.joined()]
    }

    // MARK: - weapi secret key

    private static func makeSecretKey() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<16).compactMap { _ in
            characters.randomElement(using: &generator)
        })
    }

    /// Raw RSA encryption of the reversed secret key, zero-padded on the left
    /// to the key's block size. Returns lowercase hex, or nil on any failure.
    private static func rsaEncrypt(secret: String) -> String? {
        guard let spki = Data(base64Encoded: weapiPublicKeySPKI), spki.count > 22 else {
            return nil
        }
        // Strip the 22-byte SubjectPublicKeyInfo header to get the PKCS#1 key.
        let pkcs1Key = spki.dropFirst(22)
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 1_024,
        ]
        var keyError: Unmanaged<CFError>?
        guard let publicKey = SecKeyCreateWithData(
            Data(pkcs1Key) as CFData,
            attributes as CFDictionary,
            &keyError
        ) else {
            _ = keyError?.takeRetainedValue()
            return nil
        }

        let message = Data(String(secret.reversed()).utf8)
        let blockSize = SecKeyGetBlockSize(publicKey)
        guard message.count <= blockSize else { return nil }
        var paddedMessage = Data(repeating: 0, count: blockSize)
        paddedMessage.replaceSubrange(
            (blockSize - message.count)..<blockSize,
            with: message
        )

        var encryptionError: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            publicKey,
            .rsaEncryptionRaw,
            paddedMessage as CFData,
            &encryptionError
        ) as Data? else {
            _ = encryptionError?.takeRetainedValue()
            return nil
        }
        return encrypted.map { String(format: "%02x", $0) }.joined()
    }

    /// AES-128 encryption with PKCS7 padding. CBC when `cbcIV` is given, ECB otherwise.
    private static func aes128(_ data: Data, key: String, cbcIV: String?) -> Data {
        let keyData = Data(key.utf8)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let options: CCOptions = cbcIV == nil
            ? CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode)
            : CCOptions(kCCOptionPKCS7Padding)
        let ivData = cbcIV.map { Data($0.utf8) }

        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                keyData.withUnsafeBytes { keyPtr in
                    if let ivData {
                        return ivData.withUnsafeBytes { ivPtr in
                            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                    options, keyPtr.baseAddress, keyData.count, ivPtr.baseAddress,
                                    dataPtr.baseAddress, data.count,
                                    outPtr.baseAddress, outPtr.count, &written)
                        }
                    } else {
                        return CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                       options, keyPtr.baseAddress, keyData.count, nil,
                                       dataPtr.baseAddress, data.count,
                                       outPtr.baseAddress, outPtr.count, &written)
                    }
                }
            }
        }
        precondition(status == kCCSuccess, "AES encryption failed: \(status)")
        return out.prefix(written)
    }
}

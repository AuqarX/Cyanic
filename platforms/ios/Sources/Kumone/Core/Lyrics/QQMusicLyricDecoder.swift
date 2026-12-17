import Foundation
import zlib

nonisolated enum QQMusicLyricDecoder {
    static func decode(_ encryptedHex: String) -> String? {
        // Tolerate whitespace/newlines in the hex payload
        // (build130: strict hex parsing turned formatting
        // variance into a silent decode failure).
        let compactHex = encryptedHex.filter { !$0.isWhitespace }
        guard !compactHex.isEmpty,
              let encrypted = data(fromHex: compactHex),
              let decrypted = QQMusicModifiedDES.decrypt(encrypted),
              let inflated = decompressZlib(decrypted),
              let source = String(data: inflated, encoding: .utf8) else {
            return nil
        }

        if let content = lyricContent(in: source) {
            return decodeXMLEntities(content)
        }
        return source.first == "[" ? source : nil
    }

    private static func decompressZlib(_ data: Data) -> Data? {
        var stream = z_stream()
        let initialization = zlib.inflateInit_(
            &stream,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initialization == Z_OK else { return nil }
        defer { zlib.inflateEnd(&stream) }

        return data.withUnsafeBytes { inputBytes in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: inputBytes.bindMemory(to: Bytef.self).baseAddress
            )
            stream.avail_in = uInt(data.count)
            var result = Data()
            let bufferSize = 64 * 1_024
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            var status: Int32 = Z_OK

            repeat {
                let written = buffer.withUnsafeMutableBytes { outputBytes in
                    stream.next_out = outputBytes
                        .bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(bufferSize)
                    status = zlib.inflate(&stream, Z_NO_FLUSH)
                    return bufferSize - Int(stream.avail_out)
                }
                result.append(contentsOf: buffer.prefix(written))
            } while status == Z_OK

            return status == Z_STREAM_END ? result : nil
        }
    }

    private static func data(fromHex value: String) -> Data? {
        guard value.count.isMultiple(of: 2) else { return nil }
        var result = Data(capacity: value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else {
                return nil
            }
            result.append(byte)
            index = next
        }
        return result
    }

    /// Extracts the Lyric_1 content from QRC XML. Attribute
    /// order inside the tag is not guaranteed, so LyricType
    /// and LyricContent are read independently (build130: the
    /// previous single-pattern match silently failed when QQ
    /// reordered attributes). Prefers LyricType "1" (QRC),
    /// then "0", then any Lyric_1 content.
    private static func lyricContent(in source: String) -> String? {
        guard let tagExpression = try? NSRegularExpression(
            pattern: #"<Lyric_1\b[^>]*?/>"#,
            options: [.dotMatchesLineSeparators]
        ) else {
            return nil
        }
        let fullRange = NSRange(source.startIndex..., in: source)
        var fallback: String?
        for match in tagExpression.matches(in: source, range: fullRange) {
            guard let tagRange = Range(match.range, in: source) else {
                continue
            }
            let tag = String(source[tagRange])
            guard let content = attributeValue("LyricContent", in: tag) else {
                continue
            }
            switch attributeValue("LyricType", in: tag) {
            case "1":
                return content
            case "0":
                if fallback == nil { fallback = content }
            default:
                if fallback == nil { fallback = content }
            }
        }
        return fallback
    }

    private static func attributeValue(
        _ name: String,
        in tag: String
    ) -> String? {
        let pattern = NSRegularExpression.escapedPattern(for: name)
            + #"=\"(.*?)\""#
        guard let expression = try? NSRegularExpression(
            pattern: pattern,
            options: [.dotMatchesLineSeparators]
        ),
        let match = expression.firstMatch(
            in: tag,
            range: NSRange(tag.startIndex..., in: tag)
        ),
        let range = Range(match.range(at: 1), in: tag) else {
            return nil
        }
        return String(tag[range])
    }

    private static func decodeXMLEntities(_ source: String) -> String {
        source
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

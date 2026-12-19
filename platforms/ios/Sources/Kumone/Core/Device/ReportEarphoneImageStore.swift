#if os(iOS)
import Foundation
import Observation
import UIKit

/// 听歌报告圆环中央的耳机图片（用户从相册上传，
/// 本机持久化）：存 Application Support 下的 JPEG，
/// 路径记 UserDefaults；与壁纸同口径归一化（长边
/// 800px、JPEG 0.86），小图同步解码不阻塞首帧。
@MainActor
@Observable
final class ReportEarphoneImageStore {
    static let shared = ReportEarphoneImageStore()

    private(set) var image: UIImage?

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let pathKey = "moumusic.report.earphoneImagePath.v1"
    @ObservationIgnored private let fileName = "earphone.jpg"

    private init() {
        if let path = UserDefaults.standard.string(forKey: pathKey),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            image = UIImage(data: data)
        }
    }

    @discardableResult
    func save(data: Data) -> Bool {
        guard let normalized = Self.normalizedJPEG(from: data) else { return false }
        do {
            let url = try storageURL()
            try normalized.write(to: url, options: .atomic)
            defaults.set(url.path, forKey: pathKey)
            image = UIImage(data: normalized)
            return image != nil
        } catch {
            return false
        }
    }

    func clear() {
        if let path = defaults.string(forKey: pathKey) {
            try? FileManager.default.removeItem(atPath: path)
        }
        defaults.removeObject(forKey: pathKey)
        image = nil
    }

    private func storageURL() throws -> URL {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("CyanicReport", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        return directory.appendingPathComponent(fileName)
    }

    private static func normalizedJPEG(from data: Data) -> Data? {
        guard let source = UIImage(data: data), source.size.width > 0, source.size.height > 0 else {
            return nil
        }
        let longestSide = max(source.size.width, source.size.height)
        let scale = min(1, 800 / longestSide)
        let targetSize = CGSize(width: max(1, source.size.width * scale),
                                height: max(1, source.size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let rendered = renderer.image { _ in
            source.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.jpegData(compressionQuality: 0.86)
    }
}
#endif

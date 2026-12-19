#if os(iOS)
import Foundation
import Observation
import UIKit

/// 听歌报告耳机图片（用户从相册上传，本机持久化；
/// 报告页圆环与「我的」页入口卡共用同一张）：存
/// Application Support 下的 PNG，路径记
/// UserDefaults；归一化只缩长边 800px 并保留 alpha
/// 通道（2026-12-19 用户定版：原图什么样就什么样
/// 显示，透明底不压白底、不烘焙背景），小图同步
/// 解码不阻塞首帧。
@MainActor
@Observable
final class ReportEarphoneImageStore {
    static let shared = ReportEarphoneImageStore()

    private(set) var image: UIImage?

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let pathKey = "moumusic.report.earphoneImagePath.v1"
    @ObservationIgnored private let fileName = "earphone.png"

    private init() {
        if let path = UserDefaults.standard.string(forKey: pathKey),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            image = UIImage(data: data)
        }
    }

    @discardableResult
    func save(data: Data) -> Bool {
        guard let normalized = Self.normalizedPNG(from: data) else { return false }
        do {
            let url = try storageURL()
            try normalized.write(to: url, options: .atomic)
            // 旧版 JPEG 存图迁移：新 PNG 落盘后删旧文件，
            // 路径切到 PNG（旧图白底已烘焙、无法恢复
            // 透明，重新上传即按新口径保存）。
            if let oldPath = defaults.string(forKey: pathKey), oldPath != url.path {
                try? FileManager.default.removeItem(atPath: oldPath)
            }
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

    /// 归一化为 PNG：渲染格式 opaque=false 保留
    /// alpha 通道，透明像素不烘焙任何底色；不透明
    /// 原图同样按原样存（不抠图、不加边）。
    private static func normalizedPNG(from data: Data) -> Data? {
        guard let source = UIImage(data: data), source.size.width > 0, source.size.height > 0 else {
            return nil
        }
        let longestSide = max(source.size.width, source.size.height)
        let scale = min(1, 800 / longestSide)
        let targetSize = CGSize(width: max(1, source.size.width * scale),
                                height: max(1, source.size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            source.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.pngData()
    }
}
#endif

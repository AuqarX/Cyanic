// PluginFileInfo.swift
// Cyanic 插件宿主兼容层（阶段1：低层宿主文件）
//
// 源自 Coda 0.1.7（Wow-CaiCai/Coda，提交 1e8deb6）Sources/Coda/Core/Plugins/PluginFileInfo.swift，
// 按字面移植，仅做 Cyanic 命名/目录/日志适配。Coda 以 AGPL-3.0 发布，
// 本文件保留该许可声明；分发时须遵守 AGPL-3.0（保留声明、源码可得）。

import AVFoundation
import CryptoKit
import Foundation

/// `coda.files.describe(handle)`: what a plugin may know about a file the user
/// picked — never its path. The MD5 is computed here in chunks, so the file
/// never enters the JavaScript heap.
enum PluginFileInfo {
    static func describe(_ url: URL) async throws -> [String: Any] {
        let (size, md5) = try await Task.detached(priority: .userInitiated) { () throws -> (Int64, String) in
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = Insecure.MD5()
            var length: Int64 = 0
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                hash.update(data: chunk)
                length += Int64(chunk.count)
            }
            return (length, Data(hash.finalize()).hexString)
        }.value
        var info: [String: Any] = [
            "name": url.lastPathComponent, "extension": url.pathExtension.lowercased(), "size": size, "md5": md5,
        ]
        let asset = AVURLAsset(url: url)
        let isAudio = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
        info["isAudio"] = isAudio
        guard isAudio else { return info }
        for item in (try? await asset.load(.commonMetadata)) ?? [] {
            guard let key = item.commonKey, let value = try? await item.load(.stringValue), !value.isEmpty else { continue }
            switch key {
            case .commonKeyTitle: info["title"] = value
            case .commonKeyArtist: info["artist"] = value
            case .commonKeyAlbumName: info["album"] = value
            default: break
            }
        }
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 { info["durationMs"] = Int(seconds * 1000) }
        }
        return info
    }
}

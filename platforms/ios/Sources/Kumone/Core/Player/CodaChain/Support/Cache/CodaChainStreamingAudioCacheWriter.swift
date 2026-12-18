// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/StreamingAudioCacheWriter.swift
// Port notes: Coda's `AudioCache`/`SettingsManager` wiring is replaced
// by Cyanic's `MusicCacheManager` byte-mirror sessions (the same
// sessions `MirroringResourceLoader` writes for the AVPlayer chain)
// plus the `CodaChainEngineSettings` snapshot. The byte-range file
// writer (`CodaChainStreamingAudioCacheFile`) is unchanged Coda code:
// it records only bytes playback already fetched, at their original
// offsets, and reports completion at full coverage.

import Foundation

@MainActor
final class CodaChainStreamingAudioCacheWriter {
    private nonisolated let file: CodaChainStreamingAudioCacheFile

    private init(file: CodaChainStreamingAudioCacheFile) { self.file = file }

    /// Opens a mirror session for `track`'s stream and returns the
    /// writer feeding it, or nil when mirroring is not worthwhile
    /// (cache off in settings, file URL, already cached, a mirror
    /// or download already in flight — `beginMirror` decides).
    ///
    /// On full coverage the mirror is handed to
    /// `MusicCacheManager.completeMirror`, which runs the same
    /// staging validation as the background-download path; on any
    /// failure the session is abandoned (which falls back to a
    /// background download when the cache slice had passed).
    static func make(track: Track, url: URL,
                     requestedQuality: AudioQuality, servedQuality: String?,
                     providerLabel: String?, sourceLabel: String?, platform: String?,
                     settings: CodaChainEngineSettings) async -> CodaChainStreamingAudioCacheWriter? {
        guard settings.enableAudioCache, settings.maximumCacheFileBytes > 0,
              !url.isFileURL, url.pathExtension.lowercased() != "m3u8",
              servedQuality?.lowercased() != "preview" else { return nil }
        guard let session = await MusicCacheManager.shared.beginMirror(
            track: track,
            requestedQuality: requestedQuality,
            streamURL: url,
            servedQuality: servedQuality,
            providerLabel: providerLabel,
            sourceLabel: sourceLabel,
            platform: platform) else { return nil }
        let entryID = session.entryID
        do {
            // beginMirror removes any stale file but does not create
            // one; the range writer opens with FileHandle(forUpdating:).
            if !FileManager.default.fileExists(atPath: session.fileURL.path) {
                FileManager.default.createFile(atPath: session.fileURL.path, contents: nil)
            }
            let file = try CodaChainStreamingAudioCacheFile(
                fileURL: session.fileURL,
                maximumBytes: settings.maximumCacheFileBytes) { result in
                Task { @MainActor in
                    switch result {
                    case .success(let completed):
                        // Full coverage reached: the slice gate is
                        // satisfied by definition, then registration
                        // validates and files the copy.
                        await MusicCacheManager.shared.mirrorSlicePassed(entryID: entryID)
                        await MusicCacheManager.shared.completeMirror(
                            entryID: entryID, statusCode: 200,
                            mimeType: completed.contentType)
                        CodaChainLog.info(
                            category: CodaChainLog.networkCategory,
                            message: "流式缓存镜像完成：《\(track.name.prefix(24))》",
                            detail: "\(completed.byteCount) 字节 · \(completed.contentType ?? "未知类型")",
                            runCategory: .playback)
                    case .failure:
                        await MusicCacheManager.shared.abandonMirror(entryID: entryID)
                    }
                }
            }
            return CodaChainStreamingAudioCacheWriter(file: file)
        } catch {
            await MusicCacheManager.shared.abandonMirror(entryID: entryID)
            return nil
        }
    }

    nonisolated func receive(_ chunk: CodaChainHTTPAudioDataChunk) { file.receive(chunk) }
    func cancel() { file.cancel() }
    deinit { file.cancel() }
}

// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/LiveActivity/LyricsLiveActivityArtworkStore.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

// Echo seam: MeloX loads and encodes artwork through its Artwork module
// (ArtworkDataLoader / ArtworkThumbnailEncoder). Echo does not carry that
// module, so the same fetch + thumbnail-JPEG logic is inlined here.
private enum LiveActivityArtworkImageCoder {
    nonisolated static func data(
        from sourceURL: URL,
        preferredPixelSize: Int
    ) async throws -> Data {
        let url = optimizedURL(
            sourceURL,
            preferredPixelSize: preferredPixelSize
        )
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 20
        )
        request.setValue(
            "image/jpeg,image/*;q=0.8,*/*;q=0.5",
            forHTTPHeaderField: "Accept"
        )

        let (data, response) =
            try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode),
              !data.isEmpty else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    nonisolated private static func optimizedURL(
        _ url: URL,
        preferredPixelSize: Int
    ) -> URL {
        guard url.host?.hasSuffix(".music.126.net") == true,
              var components = URLComponents(
                url: url,
                resolvingAgainstBaseURL: false
              ) else {
            return url
        }

        var queryItems = components.queryItems ?? []
        queryItems.removeAll {
            $0.name.caseInsensitiveCompare("param")
                == .orderedSame
        }
        queryItems.append(
            URLQueryItem(
                name: "param",
                value:
                    "\(preferredPixelSize)y\(preferredPixelSize)"
            )
        )
        components.queryItems = queryItems
        return components.url ?? url
    }

    nonisolated static func jpegData(
        from data: Data,
        maximumPixelSize: Int = 180,
        compressionQuality: Double = 0.82,
        maximumByteCount: Int? = nil
    ) -> Data? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            nil
        ) else {
            return nil
        }

        guard let maximumByteCount else {
            return thumbnail(
                from: source,
                maximumPixelSize: maximumPixelSize
            ).flatMap {
                encodedJPEG(
                    from: $0,
                    compressionQuality: compressionQuality
                )
            }
        }

        let qualities = [
            compressionQuality,
            min(compressionQuality, 0.58),
            min(compressionQuality, 0.44),
            min(compressionQuality, 0.32),
            min(compressionQuality, 0.20),
        ]
        let minimumPixelSize = 24
        var pixelSize = maximumPixelSize
        while pixelSize >= minimumPixelSize {
            guard let thumbnail = thumbnail(
                from: source,
                maximumPixelSize: pixelSize
            ) else {
                return nil
            }
            for quality in qualities {
                guard let encoded = encodedJPEG(
                    from: thumbnail,
                    compressionQuality: quality
                ) else {
                    continue
                }
                if encoded.count <= maximumByteCount {
                    return encoded
                }
            }
            pixelSize = Int(
                (Double(pixelSize) * 0.78).rounded(.down)
            )
        }
        return nil
    }

    nonisolated private static func thumbnail(
        from source: CGImageSource,
        maximumPixelSize: Int
    ) -> CGImage? {
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize:
                maximumPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            thumbnailOptions as CFDictionary
        )
    }

    nonisolated private static func encodedJPEG(
        from image: CGImage,
        compressionQuality: Double
    ) -> Data? {
        let output = NSMutableData()
        guard let destination =
            CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            )
        else {
            return nil
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [
                kCGImageDestinationLossyCompressionQuality:
                    compressionQuality
            ] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return output as Data
    }
}

/// Derives a fetchable artwork URL from a song's album picture string.
/// Echo seam: MeloX reads `song.album?.artworkURL`; the Echo contract only
/// guarantees `album?.picUrl`, so the URL is normalized here in one place.
func systemLyricsArtworkURL(from song: Song) -> URL? {
    guard var source = song.album?.picUrl?
        .trimmingCharacters(in: .whitespacesAndNewlines),
        !source.isEmpty else {
        return nil
    }
    if source.hasPrefix("//") {
        source = "https:\(source)"
    } else if !source.contains("://") {
        source = "https://\(source)"
    }
    guard var components = URLComponents(string: source) else {
        return nil
    }
    if components.scheme?.lowercased() == "http" {
        components.scheme = "https"
    }
    return components.url
}

@MainActor
final class LyricsLiveActivityArtworkStore {
    private static let failedRequestRetryInterval: TimeInterval = 15
    // Echo seam: MeloX used "group.moye.MeloX" for its legacy disk cache;
    // Echo's widget already uses this App Group.
    private static let appGroupIdentifier =
        "group.com.motrolrea.echomusic"
    private static let legacyArtworkDirectoryName =
        "LyricsLiveActivityArtwork"
    private static let logger = Logger(
        subsystem: "com.motrolrea.echomusic",
        category: "LyricsLiveActivityArtwork"
    )

    private struct Request: Equatable {
        let songID: Int
        let url: URL
    }

    private struct CachedArtwork {
        let request: Request
        let data: Data
    }

    private struct IngestedArtwork {
        let songID: Int
        let sourceFingerprint: Int
        let data: Data
    }

    private var request: Request?
    private var failedRequest: Request?
    private var failedRequestDate: Date?
    private var cachedArtwork: CachedArtwork?
    private var task: Task<Void, Never>?

    // Echo seam: artwork handed in by the controller's update entry point
    // (already-downloaded cover data) is encoded to the ActivityKit caps
    // and cached by song, so the URL fetch path is only a fallback.
    private var ingestedArtwork: IngestedArtwork?
    private var ingestingSongID: Int?
    private var ingestingFingerprint: Int?
    private var failedIngestFingerprint: Int?
    private var failedIngestDate: Date?
    private var ingestTask: Task<Void, Never>?

    init() {
        removeLegacyDiskCache()
    }

    deinit {
        task?.cancel()
        ingestTask?.cancel()
    }

    func cachedData(songID: Int, url: URL?) -> Data? {
        if let ingestedArtwork,
           ingestedArtwork.songID == songID {
            return ingestedArtwork.data
        }
        guard let url,
              let cachedArtwork,
              cachedArtwork.request
                == Request(songID: songID, url: url) else {
            return nil
        }
        return cachedArtwork.data
    }

    func hasIngestedData(songID: Int) -> Bool {
        ingestedArtwork?.songID == songID
            || ingestingSongID == songID
    }

    func ingest(
        songID: Int,
        artworkData: Data?,
        completion: @escaping @MainActor () -> Void
    ) {
        guard let artworkData, !artworkData.isEmpty else {
            return
        }
        let fingerprint = artworkData.count
            ^ artworkData.hashValue
        if let ingestedArtwork,
           ingestedArtwork.songID == songID,
           ingestedArtwork.sourceFingerprint == fingerprint {
            failedIngestFingerprint = nil
            failedIngestDate = nil
            // Already ingested and applied by the completion that
            // finished the original ingest. Firing completion again
            // would re-synchronize the activity on every update,
            // bypassing the controller's publication dedupe; the
            // caller's own publish path covers any real change.
            return
        }
        guard canAttemptIngest(fingerprint) else { return }
        guard ingestingSongID != songID
                || ingestingFingerprint != fingerprint
                || ingestTask == nil else {
            return
        }

        ingestTask?.cancel()
        ingestedArtwork = nil
        failedIngestFingerprint = nil
        failedIngestDate = nil
        ingestingSongID = songID
        ingestingFingerprint = fingerprint
        ingestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let jpegData = await Task.detached(
                priority: .utility
            ) {
                LiveActivityArtworkImageCoder.jpegData(
                    from: artworkData,
                    maximumPixelSize:
                        LyricsLiveActivityArtworkPolicy
                            .maximumPixelSize,
                    compressionQuality: 0.64,
                    maximumByteCount:
                        LyricsLiveActivityArtworkPolicy
                            .maximumJPEGByteCount
                )
            }.value
            guard !Task.isCancelled else {
                if ingestingSongID == songID,
                   ingestingFingerprint == fingerprint {
                    ingestingSongID = nil
                    ingestingFingerprint = nil
                    ingestTask = nil
                }
                return
            }
            guard ingestingSongID == songID,
                  ingestingFingerprint == fingerprint else {
                return
            }
            ingestingSongID = nil
            ingestingFingerprint = nil
            ingestTask = nil
            guard let jpegData else {
                failedIngestFingerprint = fingerprint
                failedIngestDate = .now
                Self.logger.error(
                    "Failed to encode ingested Live Activity artwork"
                )
                return
            }
            ingestedArtwork = IngestedArtwork(
                songID: songID,
                sourceFingerprint: fingerprint,
                data: jpegData
            )
            failedIngestFingerprint = nil
            failedIngestDate = nil
            Self.logger.notice(
                "Prepared ingested Live Activity artwork (\(jpegData.count, privacy: .public) bytes)"
            )
            completion()
        }
    }

    func prepare(
        songID: Int,
        url: URL?,
        completion: @escaping @MainActor (Data) -> Void
    ) {
        guard let url else { return }
        let newRequest = Request(songID: songID, url: url)
        guard canAttempt(newRequest) else { return }

        if let data = cachedData(songID: songID, url: url) {
            failedRequest = nil
            failedRequestDate = nil
            completion(data)
            return
        }
        guard request != newRequest || task == nil else { return }

        task?.cancel()
        cachedArtwork = nil
        failedRequest = nil
        failedRequestDate = nil
        request = newRequest
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sourceData = try await LiveActivityArtworkImageCoder.data(
                    from: url,
                    preferredPixelSize:
                        LyricsLiveActivityArtworkPolicy
                            .maximumPixelSize
                )
                try Task.checkCancellation()

                let jpegData = await Task.detached(
                    priority: .utility
                ) {
                    LiveActivityArtworkImageCoder.jpegData(
                        from: sourceData,
                        maximumPixelSize:
                            LyricsLiveActivityArtworkPolicy
                                .maximumPixelSize,
                        compressionQuality: 0.64,
                        maximumByteCount:
                            LyricsLiveActivityArtworkPolicy
                                .maximumJPEGByteCount
                    )
                }.value
                try Task.checkCancellation()
                guard let jpegData else {
                    throw URLError(.cannotDecodeContentData)
                }
                guard request == newRequest else { return }

                cachedArtwork = CachedArtwork(
                    request: newRequest,
                    data: jpegData
                )
                failedRequest = nil
                failedRequestDate = nil
                request = nil
                task = nil
                Self.logger.notice(
                    "Prepared embedded Live Activity artwork (\(jpegData.count, privacy: .public) bytes)"
                )
                completion(jpegData)
            } catch is CancellationError {
                guard request == newRequest else { return }
                request = nil
                task = nil
            } catch {
                guard request == newRequest else { return }
                failedRequest = newRequest
                failedRequestDate = .now
                request = nil
                task = nil
                Self.logger.error(
                    "Failed to prepare Live Activity artwork: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    func clear() {
        task?.cancel()
        task = nil
        request = nil
        failedRequest = nil
        failedRequestDate = nil
        cachedArtwork = nil
        ingestTask?.cancel()
        ingestTask = nil
        ingestingSongID = nil
        ingestingFingerprint = nil
        failedIngestFingerprint = nil
        failedIngestDate = nil
        ingestedArtwork = nil
    }

    private func canAttempt(
        _ newRequest: Request,
        at date: Date = .now
    ) -> Bool {
        guard failedRequest == newRequest,
              let failedRequestDate else {
            return true
        }
        return date.timeIntervalSince(failedRequestDate)
            >= Self.failedRequestRetryInterval
    }

    private func canAttemptIngest(
        _ fingerprint: Int,
        at date: Date = .now
    ) -> Bool {
        guard failedIngestFingerprint == fingerprint,
              let failedIngestDate else {
            return true
        }
        return date.timeIntervalSince(failedIngestDate)
            >= Self.failedRequestRetryInterval
    }

    private func removeLegacyDiskCache() {
        guard let containerURL =
            FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier:
                    Self.appGroupIdentifier
            )
        else {
            return
        }
        let directory = containerURL.appending(
            path: Self.legacyArtworkDirectoryName,
            directoryHint: .isDirectory
        )
        guard FileManager.default.fileExists(
            atPath: directory.path
        ) else {
            return
        }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Self.logger.error(
                "Failed to remove legacy Live Activity artwork cache: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}
#endif

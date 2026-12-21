// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit a41ea0e1e1fa69fb543d827b853fe3aff5420951.
// Source: MeloX/Core/Notifications/LyricsNotificationArtworkStore.swift
// Adapted for Echo Music system lyrics. See ThirdPartyNotices/MeloX.md.
#if os(iOS)
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers
import UserNotifications

// Echo seam: MeloX loads and encodes artwork through its Artwork module
// (ArtworkDataLoader / ArtworkThumbnailEncoder). Echo does not carry that
// module, so the same fetch + thumbnail-JPEG logic is inlined here.
private enum NotificationArtworkImageCoder {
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

        // fix222 面 C：通知封面直取归 cover 桶（改前
        // 此路径无网络计数；只加计数，不改取图逻辑）。
        let (data, response): (Data, URLResponse)
        do {
            (data, response) =
                try await URLSession.shared.data(for: request)
        } catch {
            let cancelled = error is CancellationError
                || (error as? URLError)?.code == .cancelled
            BatteryUsageStore.shared.recordNetwork(
                bucket: .cover, bytesIn: 0, bytesOut: 0, failed: !cancelled)
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        BatteryUsageStore.shared.recordNetwork(
            bucket: .cover, bytesIn: Int64(data.count), bytesOut: 0,
            failed: !(200..<300).contains(status) || data.isEmpty)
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

@MainActor
final class LyricsNotificationArtworkStore {
    private static let failedRequestRetryInterval: TimeInterval = 15
    nonisolated private static let preferredPixelSize = 256
    private static let logger = Logger(
        subsystem: "xiaxia.Auqarx.cyanic",
        category: "LyricsNotificationArtwork"
    )

    private struct Request: Equatable {
        let songID: Int
        let url: URL
    }

    private struct CachedArtwork {
        let request: Request
        let data: Data
    }

    private var request: Request?
    private var failedRequest: Request?
    private var failedRequestDate: Date?
    private var cachedArtwork: CachedArtwork?
    private var task: Task<Void, Never>?
    private let attachmentStager =
        LyricsNotificationAttachmentStager()

    deinit {
        task?.cancel()
    }

    func prepare(songID: Int, url: URL?) {
        guard let url else {
            cancelPreparation()
            return
        }

        let newRequest = Request(songID: songID, url: url)
        if cachedArtwork?.request == newRequest {
            if request != newRequest {
                task?.cancel()
                task = nil
                request = nil
            }
            failedRequest = nil
            failedRequestDate = nil
            return
        }
        guard canAttempt(newRequest),
              request != newRequest || task == nil else {
            return
        }

        task?.cancel()
        cachedArtwork = nil
        failedRequest = nil
        failedRequestDate = nil
        request = newRequest
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sourceData = try await NotificationArtworkImageCoder.data(
                    from: url,
                    preferredPixelSize:
                        Self.preferredPixelSize
                )
                try Task.checkCancellation()

                let jpegData = await Task.detached(
                    priority: .utility
                ) {
                    NotificationArtworkImageCoder.jpegData(
                        from: sourceData,
                        maximumPixelSize:
                            Self.preferredPixelSize
                    )
                }.value
                try Task.checkCancellation()
                guard let jpegData else {
                    throw URLError(
                        .cannotDecodeContentData
                    )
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
                    "Prepared notification artwork (\(jpegData.count, privacy: .public) bytes)"
                )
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
                    "Failed to prepare notification artwork: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    func attachment(
        songID: Int,
        url: URL?
    ) async -> UNNotificationAttachment? {
        guard let url else {
            return nil
        }

        let expectedRequest = Request(
            songID: songID,
            url: url
        )
        prepare(songID: songID, url: url)

        if request == expectedRequest,
           let task {
            await task.value
        }
        guard !Task.isCancelled,
              let cachedArtwork,
              cachedArtwork.request == expectedRequest else {
            return nil
        }

        do {
            return try attachmentStager.makeAttachment(
                from: cachedArtwork.data
            )
        } catch {
            if self.cachedArtwork?.request
                == expectedRequest {
                self.cachedArtwork = nil
            }
            failedRequest = expectedRequest
            failedRequestDate = .now
            Self.logger.error(
                "Failed to create notification attachment: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    func cancelPreparation() {
        task?.cancel()
        task = nil
        request = nil
        failedRequest = nil
        failedRequestDate = nil
        cachedArtwork = nil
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
}
#endif

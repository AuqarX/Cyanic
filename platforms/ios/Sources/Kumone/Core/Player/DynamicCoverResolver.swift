#if os(iOS)
import AVFoundation
import CryptoKit
import MediaPlayer
import OSLog
import UIKit

/// Resolves a track's real (provider-published) dynamic cover for the
/// lock screen: NetEase first, then QQ. Returns an empty dictionary
/// whenever no real cover is available and the caller falls back to the
/// synthetic loop. Lock screen only — in-app artwork never reads this.
///
/// Flow per track: platform lookup (NetEase dynamic-cover URL / QQ
/// dynamic-cover VIDs) → per-variant cache check → download → probe →
/// reuse-or-export to the variant size → first-frame preview → lease
/// and publish through `LockScreenAnimatedArtwork`. Definitive "no
/// cover" answers are negative-cached for 7 days in UserDefaults;
/// transport failures are not, so they retry on the next play. All work
/// runs at utility priority and is cancellable: a track change abandons
/// it without touching the static cover or playback.
@available(iOS 26.0, *)
enum DynamicCoverResolver {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Kumone", category: "DynamicCover")

    /// Lock-screen loops longer than this are truncated; the system
    /// loops the file, so 30 s is plenty for a cover.
    private static let maxDurationSeconds: Double = 30
    private static let negativeTTL: TimeInterval = 7 * 24 * 60 * 60
    private static let neteaseMaxBytes: Int64 = 50 * 1024 * 1024
    private static let qqMaxBytes: Int64 = 20 * 1024 * 1024

    private static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()

    /// Real dynamic-cover artworks keyed by the official Now Playing
    /// constants, or empty when the track has no real cover (unknown
    /// platform, negative cache, lookup/download/export failure).
    static func artworks(for track: Track, fallbackPreview: UIImage,
                         lowResolution: Bool) async -> [String: MPMediaItemAnimatedArtwork] {
        let box = PreviewBox(image: fallbackPreview)
        let variants = await runAtUtilityPriority {
            await prepare(for: track, fallbackPreview: box.image, lowResolution: lowResolution)
        }
        guard !variants.isEmpty, !Task.isCancelled else { return [:] }
        return await LockScreenAnimatedArtwork.realArtworks(from: variants)
    }

    // MARK: - Platform resolution

    private struct VariantSource: Sendable {
        enum Remote: Sendable {
            case url(URL)
            case qqVID(String)
        }
        let spec: LockScreenAnimatedArtwork.RealVariantSpec
        let cacheKey: String
        let maxBytes: Int64
        let remote: Remote
    }

    private static func prepare(for track: Track, fallbackPreview: UIImage,
                                lowResolution: Bool) async -> [LockScreenAnimatedArtwork.RealVariant] {
        // Mirror Track.playbackKey's source resolution: a missing source
        // marker means the native NetEase catalogue.
        let sourceKey = track.source?.lowercased()
            ?? track.sourceMetadata["source"]?.lowercased() ?? "wy"
        let specs = LockScreenAnimatedArtwork.realVariantSpecs(lowResolution: lowResolution)
        let sources: [VariantSource]
        switch sourceKey {
        case "wy":
            sources = await neteaseSources(for: track, specs: specs, lowResolution: lowResolution)
        case "tx":
            sources = await qqSources(for: track, specs: specs, lowResolution: lowResolution)
        default:
            return []
        }
        guard !sources.isEmpty, !Task.isCancelled else { return [] }
        return await prepareVariants(sources: sources, fallbackPreview: fallbackPreview,
                                     lowResolution: lowResolution)
    }

    private static func neteaseSources(for track: Track,
                                       specs: [LockScreenAnimatedArtwork.RealVariantSpec],
                                       lowResolution: Bool) async -> [VariantSource] {
        let songID = Int(track.sourceMetadata["songmid"] ?? "") ?? track.id
        guard songID > 0 else { return [] }
        let negativeKey = "dynamicCover.negative.netease.\(songID)"
        if isNegativeCached(negativeKey) {
            logger.info("NetEase dynamic cover negative-cached song=\(songID)")
            return []
        }
        let url: URL?
        do {
            url = try await NeteaseAPI.songDynamicCover(id: songID)
        } catch {
            logger.info("NetEase dynamic cover lookup failed song=\(songID) error=\(String(describing: error), privacy: .public)")
            logDiag("真动态封面查询失败（网易云）", detail: "歌曲：\(track.name)\n\(error.localizedDescription)", warning: true)
            return []
        }
        guard let url else {
            setNegativeCache(negativeKey)
            logDiag("网易云无真动态封面", detail: "歌曲：\(track.name)（id \(songID)）\n已记 7 天负缓存，锁屏改用合成动态封面")
            return []
        }
        clearNegativeCache(negativeKey)
        // The signed query changes per request; the cache key hashes the
        // stable URL (scheme + host + path) so a re-issued signature for
        // the same cover still hits the cache.
        let pathHash = sha256Hex(stableURLString(url))
        return specs.map { spec in
            VariantSource(
                spec: spec,
                cacheKey: "netease-dynamic-v1-\(songID)-\(pathHash)-\(spec.name)-\(lowResolution ? "lo" : "hi")",
                maxBytes: neteaseMaxBytes,
                remote: .url(url))
        }
    }

    private static func qqSources(for track: Track,
                                  specs: [LockScreenAnimatedArtwork.RealVariantSpec],
                                  lowResolution: Bool) async -> [VariantSource] {
        let songMid = track.sourceMetadata["songmid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !songMid.isEmpty else { return [] }
        let albumMid = track.sourceMetadata["albumMid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let knownAlbumMid = (albumMid?.isEmpty == false) ? albumMid : nil

        let songNegativeKey = "dynamicCover.negative.qq.song.\(songMid)"
        if isNegativeCached(songNegativeKey) {
            logger.info("QQ dynamic cover negative-cached song=\(songMid, privacy: .public)")
            return []
        }
        // The album negative cache only skips the album request; a song
        // can still carry its own cover even when its album has none.
        let includeAlbum = knownAlbumMid.map {
            !isNegativeCached("dynamicCover.negative.qq.album.\($0)")
        } ?? true

        let vids: LXCatalogService.QQDynamicCoverVIDs
        do {
            vids = try await LXCatalogService.qqDynamicCoverVIDs(
                songMid: songMid, songID: track.id, albumMid: knownAlbumMid,
                includeAlbum: includeAlbum)
        } catch {
            logger.info("QQ dynamic cover lookup failed song=\(songMid, privacy: .public) error=\(String(describing: error), privacy: .public)")
            logDiag("真动态封面查询失败（QQ）", detail: "歌曲：\(track.name)\n\(error.localizedDescription)", warning: true)
            return []
        }

        // One published shape still serves both variants; the export
        // center-crops it to the other aspect.
        let portraitVID = vids.portraitVID ?? vids.squareVID
        let squareVID = vids.squareVID ?? vids.portraitVID
        let effectiveAlbumMid = vids.albumMid ?? knownAlbumMid
        guard portraitVID != nil || squareVID != nil else {
            setNegativeCache(songNegativeKey)
            if let effectiveAlbumMid {
                setNegativeCache("dynamicCover.negative.qq.album.\(effectiveAlbumMid)")
            }
            logDiag("QQ 无真动态封面", detail: "歌曲：\(track.name)\n已记 7 天负缓存，锁屏改用合成动态封面")
            return []
        }
        clearNegativeCache(songNegativeKey)
        if let effectiveAlbumMid {
            clearNegativeCache("dynamicCover.negative.qq.album.\(effectiveAlbumMid)")
        }
        let owner = sanitized(effectiveAlbumMid ?? songMid)
        return specs.compactMap { spec in
            guard let vid = spec.name == "3x4" ? portraitVID : squareVID else { return nil }
            return VariantSource(
                spec: spec,
                cacheKey: "qq-dynamic-v1-\(owner)-\(sanitized(vid))-\(spec.name)-\(lowResolution ? "lo" : "hi")",
                maxBytes: qqMaxBytes,
                remote: .qqVID(vid))
        }
    }

    // MARK: - Variant preparation

    private static func prepareVariants(sources: [VariantSource],
                                        fallbackPreview: UIImage,
                                        lowResolution: Bool) async -> [LockScreenAnimatedArtwork.RealVariant] {
        let fm = FileManager.default
        let directory = LockScreenAnimatedArtwork.artworkCacheDirectory
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var downloads: [URL: URL] = [:]
        var results: [LockScreenAnimatedArtwork.RealVariant] = []

        for source in sources {
            guard !Task.isCancelled else { break }
            let fileURL = directory.appendingPathComponent("\(source.cacheKey).mp4")
            if await isValidRealVideo(at: fileURL, spec: source.spec) {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
                logger.info("Real cover cache hit id=\(source.cacheKey, privacy: .public)")
            } else {
                try? fm.removeItem(at: fileURL)
                guard let remote = await remoteURL(for: source) else { continue }
                let local: URL
                if let existing = downloads[remote] {
                    local = existing
                } else if let downloaded = await download(remote, maxBytes: source.maxBytes) {
                    downloads[remote] = downloaded
                    local = downloaded
                } else {
                    continue
                }
                guard await materialize(localSource: local, to: fileURL, spec: source.spec,
                                        lowResolution: lowResolution) else {
                    logger.info("Real cover materialize failed id=\(source.cacheKey, privacy: .public)")
                    continue
                }
            }
            guard let preview = await previewImage(for: fileURL, spec: source.spec,
                                                   fallback: fallbackPreview) else { continue }
            results.append(LockScreenAnimatedArtwork.RealVariant(
                infoKey: source.spec.infoKey, fileURL: fileURL,
                artworkID: source.cacheKey, preview: preview))
        }

        for local in downloads.values { try? fm.removeItem(at: local) }
        return results
    }

    /// The downloadable URL for a variant's source. QQ VIDs resolve to
    /// a URL only here, on a cache miss, so cache hits cost no extra
    /// request; the caller downloads each distinct URL once and shares
    /// it between variants.
    private static func remoteURL(for source: VariantSource) async -> URL? {
        switch source.remote {
        case .url(let url):
            return url
        case .qqVID(let vid):
            do {
                return try await LXCatalogService.qqDynamicCoverURL(vid: vid, maxBytes: source.maxBytes)
            } catch {
                logger.info("QQ dynamic cover URL lookup failed vid=\(vid, privacy: .public) error=\(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    private static func download(_ url: URL, maxBytes: Int64) async -> URL? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                         forHTTPHeaderField: "User-Agent")
        do {
            let (temporaryURL, response) = try await downloadSession.download(for: request)
            let fm = FileManager.default
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                try? fm.removeItem(at: temporaryURL)
                return nil
            }
            if http.expectedContentLength > maxBytes {
                try? fm.removeItem(at: temporaryURL)
                logger.info("Real cover download over size cap expected=\(http.expectedContentLength) cap=\(maxBytes)")
                return nil
            }
            let size = Int64((try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard size > 0, size <= maxBytes else {
                try? fm.removeItem(at: temporaryURL)
                logger.info("Real cover download rejected size=\(size) cap=\(maxBytes)")
                return nil
            }
            let destination = fm.temporaryDirectory
                .appendingPathComponent("dynamic-cover-\(UUID().uuidString).mp4")
            try fm.moveItem(at: temporaryURL, to: destination)
            return destination
        } catch {
            logger.info("Real cover download failed error=\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: - Probe, reuse, export

    private struct Probe {
        let duration: Double
        let naturalSize: CGSize
        let transform: CGAffineTransform
        let displaySize: CGSize
        let frameRate: Float
        let isH264: Bool
        let hasAudio: Bool
    }

    private static func probe(_ url: URL) async -> Probe? {
        let asset = AVURLAsset(url: url)
        do {
            guard try await asset.load(.isPlayable) else { return nil }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else { return nil }
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            let naturalSize = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let frameRate = try await track.load(.nominalFrameRate)
            let descriptions = try await track.load(.formatDescriptions)
            let isH264 = descriptions.contains {
                CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264
            }
            let oriented = CGRect(origin: .zero, size: naturalSize).applying(transform)
            let displaySize = CGSize(width: abs(oriented.width), height: abs(oriented.height))
            guard displaySize.width > 0, displaySize.height > 0 else { return nil }
            let hasAudio = try await asset.loadTracks(withMediaType: .audio).isEmpty == false
            return Probe(duration: duration, naturalSize: naturalSize, transform: transform,
                         displaySize: displaySize, frameRate: frameRate, isH264: isH264,
                         hasAudio: hasAudio)
        } catch {
            return nil
        }
    }

    /// A cached/exported real cover is usable when it plays, carries a
    /// video track, matches the variant aspect and stays within the
    /// loop duration bound.
    private static func isValidRealVideo(at url: URL,
                                         spec: LockScreenAnimatedArtwork.RealVariantSpec) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let probe = await probe(url) else { return false }
        let targetAspect = spec.size.width / spec.size.height
        let aspect = probe.displaySize.width / probe.displaySize.height
        return abs(aspect - targetAspect) < 0.01 && probe.duration <= maxDurationSeconds + 0.5
    }

    /// Turns a downloaded source into the variant's cache file: direct
    /// reuse when the source already matches the variant aspect and
    /// constraints, otherwise a center-crop export. Either way the
    /// result is validated before it is published into the cache.
    private static func materialize(localSource: URL, to destination: URL,
                                    spec: LockScreenAnimatedArtwork.RealVariantSpec,
                                    lowResolution: Bool) async -> Bool {
        guard let probe = await probe(localSource) else { return false }
        let targetAspect = spec.size.width / spec.size.height
        let sourceAspect = probe.displaySize.width / probe.displaySize.height
        // Direct reuse additionally requires a silent source: the
        // export paths drop audio, a copied file would keep it.
        let canReuse = abs(sourceAspect - targetAspect) < 0.001
            && probe.frameRate <= 60
            && probe.duration <= maxDurationSeconds
            && probe.isH264
            && !probe.hasAudio
        if canReuse {
            let fm = FileManager.default
            let temporary = temporaryURL(for: destination)
            do {
                try fm.copyItem(at: localSource, to: temporary)
                try publish(temporary: temporary, to: destination)
            } catch {
                try? fm.removeItem(at: temporary)
                return false
            }
        } else {
            guard await export(localSource: localSource, probe: probe,
                               to: destination, spec: spec,
                               lowResolution: lowResolution) else { return false }
        }
        return await isValidRealVideo(at: destination, spec: spec)
    }

    /// Center-crop export dispatcher. Upright sources (the normal case
    /// for provider covers) go through the reader/writer path, which
    /// decodes and encodes with VideoToolbox and keeps working while
    /// the app is backgrounded behind the lock screen — an
    /// `AVVideoComposition` export cannot use the GPU there and would
    /// fail on exactly the auto-next track changes this feature serves.
    /// Rotated sources (non-identity preferred transform) need the
    /// composition path to bake orientation in; it is also the second
    /// chance when the reader path rejects a source.
    private static func export(localSource: URL, probe: Probe, to destination: URL,
                               spec: LockScreenAnimatedArtwork.RealVariantSpec,
                               lowResolution: Bool) async -> Bool {
        if probe.transform.isIdentity,
           await exportWithReaderWriter(localSource: localSource, probe: probe,
                                        to: destination, spec: spec,
                                        lowResolution: lowResolution) {
            return true
        }
        guard !Task.isCancelled else { return false }
        return await exportWithComposition(localSource: localSource, probe: probe,
                                           to: destination, spec: spec)
    }

    /// Decode → scale-to-fill → H.264 encode, mirroring the synthetic
    /// renderer's writer settings (3 Mb/s high tier, 1.2 Mb/s low).
    /// Frames above the target rate are dropped by presentation time;
    /// the reader's time range truncates to 30 s; audio is not read.
    private static func exportWithReaderWriter(localSource: URL, probe: Probe, to destination: URL,
                                               spec: LockScreenAnimatedArtwork.RealVariantSpec,
                                               lowResolution: Bool) async -> Bool {
        let asset = AVURLAsset(url: localSource)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let sourceTrack = tracks.first else {
            return false
        }
        let exportSeconds = min(probe.duration, maxDurationSeconds)
        let timeRange = CMTimeRange(start: .zero,
                                    duration: CMTime(seconds: exportSeconds, preferredTimescale: 600))
        let sourceFPS = probe.frameRate > 0 ? probe.frameRate : 30
        let targetFPS: Int32 = sourceFPS > 60 ? 30 : Int32(min(60, max(1, sourceFPS.rounded())))
        let frameInterval = 1.0 / Double(targetFPS)

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return false
        }
        reader.timeRange = timeRange
        let width = Int(spec.size.width), height = Int(spec.size.height)
        let output = AVAssetReaderTrackOutput(track: sourceTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
        ])
        guard reader.canAdd(output) else { return false }
        reader.add(output)

        let temporary = temporaryURL(for: destination)
        let fm = FileManager.default
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        } catch {
            return false
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: lowResolution ? 1_200_000 : 3_000_000,
                AVVideoExpectedSourceFrameRateKey: targetFPS,
            ],
        ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            try? fm.removeItem(at: temporary)
            return false
        }

        var started = false
        var writtenFrames = 0
        var firstPTS = CMTime.zero
        var lastKeptSeconds = -Double.greatestFiniteMagnitude
        var lastEndTime = CMTime.zero
        while reader.status == .reading {
            guard !Task.isCancelled else {
                reader.cancelReading()
                writer.cancelWriting()
                try? fm.removeItem(at: temporary)
                return false
            }
            guard let sample = output.copyNextSampleBuffer() else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let ptsSeconds = pts.seconds
            guard ptsSeconds.isFinite else { continue }
            if started, ptsSeconds - lastKeptSeconds < frameInterval - 0.001 { continue }
            if !started {
                // Rebase onto a zero-based timeline so the published
                // file's first frame sits at time zero, where the
                // preview generator looks for it.
                firstPTS = pts
                writer.startSession(atSourceTime: .zero)
                started = true
            }
            guard let rebased = Self.rebased(sample, by: firstPTS) else { continue }
            while !input.isReadyForMoreMediaData {
                guard !Task.isCancelled, writer.status == .writing else {
                    reader.cancelReading()
                    writer.cancelWriting()
                    try? fm.removeItem(at: temporary)
                    return false
                }
                try? await Task.sleep(nanoseconds: 4_000_000)
            }
            guard input.append(rebased) else {
                reader.cancelReading()
                writer.cancelWriting()
                try? fm.removeItem(at: temporary)
                return false
            }
            writtenFrames += 1
            lastKeptSeconds = ptsSeconds
            let rebasedPTS = CMSampleBufferGetPresentationTimeStamp(rebased)
            let sampleDuration = CMSampleBufferGetDuration(rebased)
            lastEndTime = sampleDuration.isNumeric ? rebasedPTS + sampleDuration : rebasedPTS
        }
        guard started, writtenFrames > 0, reader.status == .completed,
              writer.status == .writing, !Task.isCancelled else {
            if writer.status == .writing { writer.cancelWriting() }
            try? fm.removeItem(at: temporary)
            return false
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: lastEndTime)
        await writer.finishWriting()
        guard writer.status == .completed, !Task.isCancelled else {
            try? fm.removeItem(at: temporary)
            return false
        }
        do {
            try publish(temporary: temporary, to: destination)
            logger.info("Real cover reader export done frames=\(writtenFrames) fps=\(targetFPS)")
            return true
        } catch {
            try? fm.removeItem(at: temporary)
            return false
        }
    }

    /// Copies a sample buffer shifted by `offset` so the export
    /// timeline starts at zero.
    private static func rebased(_ sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        let decode = CMSampleBufferGetDecodeTimeStamp(sample)
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sample),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample) - offset,
            decodeTimeStamp: decode.isNumeric ? decode - offset : .invalid)
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(nil, sample, 1, &timing, &copy)
        return status == noErr ? copy : nil
    }

    /// Composition export for rotated sources: scale-to-fill into the
    /// variant size with orientation baked in, frame rate capped
    /// (sources above 60 fps come down to 30), duration truncated to
    /// 30 s, audio dropped (a cover loop needs none).
    private static func exportWithComposition(localSource: URL, probe: Probe, to destination: URL,
                                              spec: LockScreenAnimatedArtwork.RealVariantSpec) async -> Bool {
        let asset = AVURLAsset(url: localSource)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let sourceTrack = tracks.first else {
            return false
        }
        let exportSeconds = min(probe.duration, maxDurationSeconds)
        let timeRange = CMTimeRange(start: .zero,
                                    duration: CMTime(seconds: exportSeconds, preferredTimescale: 600))

        let compositionAsset = AVMutableComposition()
        guard let compositionTrack = compositionAsset.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return false
        }
        do {
            try compositionTrack.insertTimeRange(timeRange, of: sourceTrack, at: .zero)
        } catch {
            return false
        }
        // The layer instruction applies the full fill transform (source
        // orientation included), so the composition track itself stays
        // unrotated to avoid applying the orientation twice.
        compositionTrack.preferredTransform = .identity

        let sourceFPS = probe.frameRate > 0 ? probe.frameRate : 30
        let fps: Int32 = sourceFPS > 60 ? 30 : Int32(min(60, max(1, sourceFPS.rounded())))
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = spec.size
        videoComposition.frameDuration = CMTime(value: 1, timescale: fps)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = timeRange
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
        layer.setTransform(fillTransform(probe: probe, targetSize: spec.size), at: .zero)
        instruction.layerInstructions = [layer]
        videoComposition.instructions = [instruction]

        guard let session = AVAssetExportSession(asset: compositionAsset,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            return false
        }
        let temporary = temporaryURL(for: destination)
        session.outputURL = temporary
        session.outputFileType = .mp4
        session.videoComposition = videoComposition
        session.timeRange = timeRange
        session.shouldOptimizeForNetworkUse = true

        let box = ExportBox(session: session)
        let completed = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                box.session.exportAsynchronously {
                    continuation.resume(returning: box.session.status == .completed)
                }
            }
        } onCancel: {
            box.session.cancelExport()
        }
        let fm = FileManager.default
        guard completed, !Task.isCancelled else {
            try? fm.removeItem(at: temporary)
            return false
        }
        do {
            try publish(temporary: temporary, to: destination)
            return true
        } catch {
            try? fm.removeItem(at: temporary)
            return false
        }
    }

    /// Scale-to-fill transform from the source's natural pixels into
    /// the target size: apply the track orientation, normalize its
    /// origin, scale by the fill factor, then center.
    private static func fillTransform(probe: Probe, targetSize: CGSize) -> CGAffineTransform {
        let oriented = CGRect(origin: .zero, size: probe.naturalSize).applying(probe.transform)
        let displayWidth = abs(oriented.width)
        let displayHeight = abs(oriented.height)
        let scale = max(targetSize.width / displayWidth, targetSize.height / displayHeight)
        let tx = (targetSize.width - displayWidth * scale) / 2
        let ty = (targetSize.height - displayHeight * scale) / 2
        return probe.transform
            .concatenated(CGAffineTransform(translationX: -oriented.origin.x, y: -oriented.origin.y))
            .concatenated(CGAffineTransform(scaleX: scale, y: scale))
            .concatenated(CGAffineTransform(translationX: tx, y: ty))
    }

    // MARK: - Preview

    /// The preview is the published file's own first frame (orientation
    /// applied, aspect-filled to the variant size), so the system's
    /// preview-to-video crossfade has no framing jump. The static cover
    /// is only a fallback for a generator failure.
    private static func previewImage(for fileURL: URL,
                                     spec: LockScreenAnimatedArtwork.RealVariantSpec,
                                     fallback: UIImage) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: fileURL))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = spec.size
        if let cgImage = try? await generator.image(at: .zero).image {
            return aspectFilled(cgImage: cgImage, size: spec.size)
        }
        // A reused source whose first frame sits slightly after zero
        // can miss the exact-time request; the nearest early frame is
        // still the cover's opening frame.
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        if let cgImage = try? await generator.image(at: .zero).image {
            return aspectFilled(cgImage: cgImage, size: spec.size)
        }
        guard let cgImage = fallback.cgImage else { return fallback }
        return aspectFilled(cgImage: cgImage, size: spec.size)
    }

    private static func aspectFilled(cgImage: CGImage, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let image = UIImage(cgImage: cgImage)
            let ratio = max(size.width / image.size.width, size.height / image.size.height)
            let drawSize = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2,
                                  y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
    }

    // MARK: - Cache plumbing

    private static func temporaryURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent("\(destination.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).tmp.mp4")
    }

    private static func publish(temporary: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: destination)
        }
    }

    private static func stableURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.query = nil
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    private static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitized(_ value: String) -> String {
        String(value.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }

    // MARK: - Negative cache (UserDefaults, 7-day TTL)

    private static func isNegativeCached(_ key: String) -> Bool {
        let stamp = UserDefaults.standard.double(forKey: key)
        guard stamp > 0 else { return false }
        if Date().timeIntervalSince1970 - stamp < negativeTTL { return true }
        UserDefaults.standard.removeObject(forKey: key)
        return false
    }

    private static func setNegativeCache(_ key: String) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
    }

    private static func clearNegativeCache(_ key: String) {
        UserDefaults.standard.removeObject(forKey: key)
    }

    // MARK: - Helpers

    private struct PreviewBox: @unchecked Sendable {
        let image: UIImage
    }

    private final class ExportBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(session: AVAssetExportSession) { self.session = session }
    }

    /// Runs `operation` on a utility-priority detached task while still
    /// forwarding cancellation from the caller's task (a track change
    /// must abandon downloads and exports, not just stop waiting).
    private static func runAtUtilityPriority<T: Sendable>(
        _ operation: @escaping @Sendable () async -> T
    ) async -> T {
        let task = Task.detached(priority: .utility) { await operation() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func logDiag(_ message: String, detail: String, warning: Bool = false) {
        Task { @MainActor in
            DiagnosticLogStore.shared.append(
                level: warning ? .warning : .info,
                category: "动态封面", message: message, detail: detail)
        }
    }
}
#endif

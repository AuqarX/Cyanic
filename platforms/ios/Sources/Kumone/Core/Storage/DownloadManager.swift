#if os(iOS)
import AVFoundation
import Combine
import Observation
import Foundation

/// Downloads audio through the user's imported custom sources
/// only (Coda's download path): the CodaChain resolver asks the
/// scripts at the quality chosen by the user, and the served
/// quality token is stored so the library never claims a quality
/// the source did not serve.
@MainActor
@Observable
final class DownloadManager: NSObject {
    struct Record: Codable, Identifiable, Hashable {
        let id: String
        let track: Track
        let quality: String
        let fileName: String
        let createdAt: Date

        var fileURL: URL { DownloadManager.downloadDirectory.appendingPathComponent(fileName) }
    }

    struct ActiveDownload: Identifiable {
        let id: String
        let track: Track
        let requestedQuality: AudioQuality
        var fraction: Double?
    }

    static let shared = DownloadManager()

    private(set) var records: [Record] = [] {
        didSet { rebuildRecordIndex() }
    }
    /// id→Record 索引（build130）：record(for:) 是
    /// 播放与列表渲染热路径，原线性扫描随下载数
    /// 变贵；索引随 records 变更重建（变更是低频
    /// 事件），查询 O(1)。同 id 重复记录保留首个
    /// （最新），文件缺失时回退同 id 线性找。
    private var recordIndex: [String: Record] = [:]

    private func rebuildRecordIndex() {
        recordIndex = Dictionary(records.map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        // Records only enter `records` after their file is
        // on disk (manifest load filters missing files,
        // download completion inserts after the move), so
        // presence seeds as true; the 60 s re-stat in
        // `fileExists(for:)` covers external deletion.
        let now = ProcessInfo.processInfo.systemUptime
        for record in records where filePresence[record.fileName] == nil {
            filePresence[record.fileName] = (true, now)
        }
    }

    /// File-presence cache (perf fix 1.6): `record(for:)`
    /// used to stat the file on every hit. Presence is
    /// known at load (the manifest load filters missing
    /// files) and at download completion (the record is
    /// inserted after the file lands), so hits trust the
    /// cache; an entry older than 60 s re-stats once, and
    /// delete/load invalidate explicitly.
    @ObservationIgnored private var filePresence:
        [String: (exists: Bool, checkedAt: TimeInterval)] = [:]
    private static let presenceLifetime: TimeInterval = 60

    private func fileExists(for record: Record) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = filePresence[record.fileName],
           now - cached.checkedAt < Self.presenceLifetime {
            return cached.exists
        }
        let exists = FileManager.default.fileExists(atPath: record.fileURL.path)
        filePresence[record.fileName] = (exists, now)
        return exists
    }
    private(set) var activeDownloads: [String: ActiveDownload] = [:]
    /// False until the download manifest has been read and
    /// reconciled with the files on disk off the main actor.
    /// Reading `downloads.json` plus one `fileExists` per record
    /// used to run synchronously in `init`; playback lookups
    /// (`record(for:)`) finish the load synchronously if they
    /// arrive first, so a downloaded track is never mistaken for
    /// a streaming one.
    private(set) var isLoaded = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    private var downloadTokens: [String: UUID] = [:]
    /// Download queue (heat fix H32): at most 3 jobs
    /// resolve+download at once; the rest wait here
    /// (their rows already show in activeDownloads).
    /// Batch downloads used to spawn every track's
    /// full custom-source race plus transfer at once.
    private struct DownloadJob {
        let key: String
        let track: Track
        let requestedQuality: AudioQuality
        let pin: CustomSourcePin?
    }
    @ObservationIgnored private var downloadQueue: [DownloadJob] = []
    @ObservationIgnored private var runningDownloadCount = 0
    private static let maxConcurrentDownloads = 3
    /// Last published progress per download (heat fix
    /// H33): progress writes are throttled to 1%
    /// steps or 250 ms, whichever comes first.
    @ObservationIgnored private var lastProgressPublish:
        [String: (fraction: Double?, at: TimeInterval)] = [:]
    @ObservationIgnored private var continuations: [Int: CheckedContinuation<(URL, URLResponse), Error>] = [:]
    @ObservationIgnored private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    private nonisolated static var applicationDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
    }

    nonisolated static var downloadDirectory: URL {
        applicationDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    private nonisolated static var manifestURL: URL {
        applicationDirectory.appendingPathComponent("downloads.json")
    }

    private override init() {
        super.init()
        loadTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                Self.loadManifest()
            }.value
            guard let self, !Task.isCancelled, !self.isLoaded else { return }
            self.records = loaded.records
            self.isLoaded = true
            self.loadTask = nil
            if loaded.needsResave { self.save() }
        }
    }

    private nonisolated static func loadManifest() -> (records: [Record], needsResave: Bool) {
        try? FileManager.default.createDirectory(at: downloadDirectory,
                                                 withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: manifestURL),
              let stored = try? JSONDecoder().decode([Record].self, from: data) else {
            return ([], false)
        }
        let existing = stored.filter {
            FileManager.default.fileExists(atPath: $0.fileURL.path)
        }
        return (existing, existing.count != stored.count)
    }

    private func ensureLoaded() {
        guard !isLoaded else { return }
        loadTask?.cancel()
        loadTask = nil
        let loaded = Self.loadManifest()
        records = loaded.records
        isLoaded = true
        if loaded.needsResave { save() }
    }

    func record(for track: Track) -> Record? {
        record(forPlaybackKey: track.normalizedForLXPlayback().playbackKey)
    }

    /// Key-based lookup for callers already holding the
    /// normalized playback key (perf fix 1.6): skips the
    /// normalize+key construction and, on a fresh presence
    /// entry, the file stat.
    func record(forPlaybackKey key: String) -> Record? {
        ensureLoaded()
        if let indexed = recordIndex[key] {
            if fileExists(for: indexed) {
                return indexed
            }
            // 索引首条文件缺失（同 id 重复下载的旧
            // 记录）：回退同 id 找文件仍在的一条，
            // 与原线性 first 语义一致。
            return records.first {
                $0.id == key && fileExists(for: $0)
            }
        }
        return nil
    }

    /// The preferred download tier: the current network's
    /// desired quality, or the highest a source serves.
    var preferredDownloadQuality: AudioQuality {
        SettingsManager.shared.preferredDownloadQuality
    }

    func download(_ track: Track, quality: AudioQuality? = nil,
                  pin: CustomSourcePin? = nil) {
        let normalized = track.normalizedForLXPlayback()
        let key = normalized.playbackKey
        guard record(for: normalized) == nil else {
            FeedbackCenter.shared.show("歌曲已经下载", kind: .info)
            return
        }
        guard tasks[key] == nil,
              !downloadQueue.contains(where: { $0.key == key }) else { return }

        let requestedQuality = pin?.quality ?? quality ?? preferredDownloadQuality
        activeDownloads[key] = ActiveDownload(id: key, track: normalized,
                                              requestedQuality: requestedQuality,
                                              fraction: nil)
        FeedbackCenter.shared.show("正在解析并下载 \(normalized.name)", kind: .info)
        downloadQueue.append(DownloadJob(
            key: key, track: normalized,
            requestedQuality: requestedQuality, pin: pin))
        pumpDownloadQueue()
    }

    /// Starts queued jobs up to the concurrency cap
    /// (H32). Called on enqueue and on every job exit.
    private func pumpDownloadQueue() {
        while runningDownloadCount < Self.maxConcurrentDownloads,
              !downloadQueue.isEmpty {
            let job = downloadQueue.removeFirst()
            runningDownloadCount += 1
            startDownload(job)
        }
    }

    private func startDownload(_ job: DownloadJob) {
        let key = job.key
        let normalized = job.track
        let requestedQuality = job.requestedQuality
        let pin = job.pin
        // Token guards the exit cleanup: delete() followed by
        // an immediate re-download registers a new task under
        // the same key before this task's defer runs; the old
        // defer must only release its own concurrency slot,
        // never the new task's registrations.
        let token = UUID()
        downloadTokens[key] = token
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.downloadTokens[key] == token {
                    self.downloadTokens[key] = nil
                    self.activeDownloads[key] = nil
                    self.tasks[key] = nil
                    self.lastProgressPublish[key] = nil
                }
                self.runningDownloadCount -= 1
                self.pumpDownloadQueue()
            }
            do {
                // Downloads come only from the custom sources
                // (Coda `CustomSourceDownload`): a named pin
                // when picked, else the full custom race.
                let resource: CodaChainCustomSourceDownload.Resource
                if let pin {
                    resource = try await CodaChainCustomSourceDownload.resource(
                        track: normalized, pin: pin)
                } else {
                    resource = try await CodaChainCustomSourceDownload.resource(
                        track: normalized, quality: requestedQuality)
                }
                let (temporaryURL, response) = try await self.downloadFile(
                    from: resource.url, headers: resource.headers, key: key)
                if let response = response as? HTTPURLResponse,
                   !(200..<300).contains(response.statusCode) {
                    throw DownloadError.http(response.statusCode)
                }

                try FileManager.default.createDirectory(at: Self.downloadDirectory,
                                                         withIntermediateDirectories: true)
                let fileName = "\(UUID().uuidString).\(resource.format)"
                let destination = Self.downloadDirectory.appendingPathComponent(fileName)
                try? FileManager.default.removeItem(at: destination)
                if let lock = resource.lock {
                    // An encrypted download is stored decrypted
                    // (the key trailer is kept, as Coda keeps it);
                    // the lock covers every scheme, Qishui's
                    // encrypted MP4 included. The whole-file
                    // decrypt runs detached (perf fix 5.9),
                    // mirroring the playback path: on the main
                    // actor it froze the UI for the duration of
                    // a lossless decrypt.
                    let decrypt = Task.detached(priority: .userInitiated) {
                        try lock.decryptFile(
                            temporaryURL, to: destination,
                            keepsTrailer: true)
                    }
                    _ = try await withTaskCancellationHandler {
                        try await decrypt.value
                    } onCancel: {
                        decrypt.cancel()
                    }
                    try? FileManager.default.removeItem(at: temporaryURL)
                } else {
                    try FileManager.default.moveItem(at: temporaryURL, to: destination)
                }
                // The landed file must prove the whole song
                // arrived (Coda `OfflineAudioValidator`): a
                // plain download matches the served size, and
                // every file decodes end to end at the track's
                // duration. A file that fails is removed, not
                // recorded.
                do {
                    let expectedBytes = resource.lock == nil && resource.byteCount > 0
                        ? resource.byteCount : nil
                    let duration = Double(normalized.durationMS) / 1000
                    let validate = Task.detached(priority: .utility) {
                        try DownloadedAudioValidator.validate(
                            url: destination, expectedBytes: expectedBytes,
                            duration: duration)
                    }
                    try await withTaskCancellationHandler {
                        try await validate.value
                    } onCancel: {
                        validate.cancel()
                    }
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
                let item = Record(id: key, track: normalized,
                                  quality: resource.servedQuality.lxType,
                                  fileName: fileName, createdAt: Date())
                records.insert(item, at: 0)
                save()
                FeedbackCenter.shared.show("已下载 \(normalized.name)", kind: .success)
            } catch is CancellationError {
                // A cancelled task is silent; the user can start it again.
            } catch {
                FeedbackCenter.shared.show("下载失败：\(error.localizedDescription)", kind: .failure)
            }
        }
        tasks[key] = task
    }

    func downloadBatch(_ tracks: [Track], quality: AudioQuality) {
        for track in tracks { download(track, quality: quality) }
    }

    /// Tiers the custom sources are already known to serve
    /// for this song (the download sheet's automatic menu
    /// reads the search object's known answers; asking is
    /// the sheet's own 查询其余）.
    func knownQualities(for track: Track) -> [AudioQuality] {
        let search = CodaChainCustomSourceSearch(track: track.normalizedForLXPlayback())
        var seen = Set<String>()
        var tiers: [AudioQuality] = []
        for source in search.sources {
            for platform in source.platforms {
                for row in platform.rows {
                    guard let quality = row.result?.found?.quality else { continue }
                    if seen.insert(quality.lxType).inserted { tiers.append(quality) }
                }
            }
        }
        return tiers.sorted { AudioSourceTiers.rank($0) > AudioSourceTiers.rank($1) }
    }

    func delete(_ record: Record) {
        ensureLoaded()
        tasks[record.id]?.cancel()
        tasks[record.id] = nil
        downloadTokens[record.id] = nil
        downloadQueue.removeAll { $0.key == record.id }
        lastProgressPublish[record.id] = nil
        activeDownloads[record.id] = nil
        try? FileManager.default.removeItem(at: record.fileURL)
        filePresence[record.fileName] = nil
        records.removeAll { $0.id == record.id }
        save()
    }

    private func downloadFile(from url: URL, headers: [String: String],
                              key: String) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var request = URLRequest(url: url)
                for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
                let task = session.downloadTask(with: request)
                task.taskDescription = key
                continuations[task.taskIdentifier] = continuation
                task.resume()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.session.getAllTasks { tasks in
                    tasks.first(where: { $0.taskDescription == key })?.cancel()
                }
            }
        }
    }

    @ObservationIgnored private let saveQueue = DispatchQueue(label: "moumusic.downloads.manifest",
                                          qos: .utility)

    private func save() {
        let snapshot = records
        saveQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: Self.manifestURL, options: .atomic)
        }
    }

    private static func fileExtension(for url: URL, format: String?) -> String {
        let known = ["mp3", "m4a", "flac", "wav", "aac", "ogg", "opus"]
        if let format, known.contains(format.lowercased()) { return format.lowercased() }
        let ext = url.pathExtension.lowercased()
        return known.contains(ext) ? ext : "m4a"
    }

    private enum DownloadError: LocalizedError {
        case http(Int)
        case temporaryFile
        case noCustomSource
        case noStream

        var errorDescription: String? {
            switch self {
            case .http(let status): return "服务器返回 HTTP \(status)"
            case .temporaryFile: return "无法保存下载文件"
            case .noCustomSource: return "没有可用的音源，请先在自定义源管理中导入并启用音源"
            case .noStream: return "音源没有返回可下载的地址"
            }
        }
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        let fraction = totalBytesExpectedToWrite > 0
            ? min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
            : nil
        Task { @MainActor [weak self] in
            guard let self, var item = self.activeDownloads[key] else { return }
            // Heat fix H33: publish at most on a 1%
            // step or every 250 ms (was: every data
            // chunk hopped to the main actor and
            // re-rendered the downloads list).
            let now = ProcessInfo.processInfo.systemUptime
            if let last = self.lastProgressPublish[key] {
                if fraction == nil, last.fraction == nil { return }
                let stepped = (fraction ?? -1) - (last.fraction ?? -1) >= 0.01
                    || fraction == 1
                guard stepped || now - last.at >= 0.25 else { return }
            }
            self.lastProgressPublish[key] = (fraction, now)
            item.fraction = fraction
            self.activeDownloads[key] = item
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // URLSession deletes its temporary file after this callback returns.
        // Move it to a stable staging path before resuming the continuation.
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("EchoMusic-\(UUID().uuidString).download")
        let moved = (try? {
            try FileManager.default.moveItem(at: location, to: destination)
            return true
        }()) ?? false
        Task { @MainActor [weak self] in
            guard let self, let continuation = self.continuations.removeValue(forKey: downloadTask.taskIdentifier) else { return }
            if moved {
                let response = downloadTask.response ?? URLResponse(
                    url: downloadTask.currentRequest?.url ?? URL(string: "about:blank")!,
                    mimeType: nil, expectedContentLength: 0, textEncodingName: nil)
                continuation.resume(returning: (destination, response))
            } else {
                continuation.resume(throwing: DownloadError.temporaryFile)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor [weak self] in
            self?.continuations.removeValue(forKey: task.taskIdentifier)?.resume(throwing: error)
        }
    }
}

/// A landed download proves the whole song arrived before it
/// is recorded (Coda `OfflineAudioValidator`): an HTTP 200 or
/// a playable header is not evidence. A plain download must
/// match the served size exactly; every file must decode
/// end to end at the track's duration. Coda's checksum leg
/// has no Cyanic counterpart (no content MD5 is served).
private enum DownloadedAudioValidator {
    enum Failure: LocalizedError {
        case incomplete
        case invalidAudio

        var errorDescription: String? {
            switch self {
            case .incomplete: return "下载不完整，请重试"
            case .invalidAudio: return "下载的文件无法播放，请重试"
            }
        }
    }

    static func validate(url: URL, expectedBytes: Int64?,
                         duration: Double) throws {
        if let expectedBytes {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard size.map(Int64.init) == expectedBytes else { throw Failure.incomplete }
        }
        do {
            let audio = try AVAudioFile(forReading: url)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16_384),
                  audio.processingFormat.sampleRate > 0 else { throw Failure.invalidAudio }
            var frames: Int64 = 0
            while audio.framePosition < audio.length {
                let count = AVAudioFrameCount(min(Int64(buffer.frameCapacity), audio.length - audio.framePosition))
                try audio.read(into: buffer, frameCount: count)
                guard buffer.frameLength > 0 else { throw Failure.invalidAudio }
                frames += Int64(buffer.frameLength)
            }
            let decoded = Double(frames) / audio.processingFormat.sampleRate
            guard frames > 0, abs(decoded - duration) <= max(2, duration * 0.03) else {
                throw Failure.invalidAudio
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.invalidAudio
        }
    }
}
#endif

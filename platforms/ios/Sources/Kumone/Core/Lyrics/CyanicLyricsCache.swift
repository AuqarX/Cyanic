import Foundation

/// Cache identity for one lyric load (fix175): the song's
/// identity, the source preference, the automatic-mode
/// source switches, the plugin supply serving NetEase and
/// QQ (`<plugin>@<version>`, nil when no plugin answers),
/// and the pipeline version. Any change produces a
/// different key, so lyrics cached under another supply
/// or switch combination are never served.
nonisolated struct CyanicLyricsCacheKey: Hashable, Sendable {
    // fix178: v2 — manual preferences now fall back to
    // the automatic race, so pre-v2 negative entries
    // written by the single-source manual mode (and any
    // custom-era winners) must not suppress the new
    // behaviour; the bump refetches each song once.
    static let pipelineVersion = "cyanic-lyrics-v2"

    let songID: Int
    let qqSongMid: String?
    let kugouHash: String?
    let title: String
    let artist: String
    let durationSeconds: Int
    let preference: LyricSourcePreference
    let amllEnabled: Bool
    let qqEnabled: Bool
    let kugouEnabled: Bool
    let lrclibEnabled: Bool
    let neteaseSupply: String?
    let qqSupply: String?

    init(
        song: LyricsSongMetadata,
        preference: LyricSourcePreference,
        amllEnabled: Bool,
        qqEnabled: Bool,
        kugouEnabled: Bool,
        lrclibEnabled: Bool,
        neteaseSupply: String?,
        qqSupply: String?
    ) {
        songID = song.id
        qqSongMid = song.qqSongMid
        kugouHash = song.kugouHash
        title = song.title
        artist = song.artist
        durationSeconds = song.durationSeconds
        self.preference = preference
        self.amllEnabled = amllEnabled
        self.qqEnabled = qqEnabled
        self.kugouEnabled = kugouEnabled
        self.lrclibEnabled = lrclibEnabled
        self.neteaseSupply = neteaseSupply
        self.qqSupply = qqSupply
    }

    /// Canonical string hashed into the on-disk file name.
    var canonicalDescription: String {
        [
            Self.pipelineVersion,
            String(songID),
            qqSongMid ?? "-",
            kugouHash ?? "-",
            title,
            artist,
            String(durationSeconds),
            preference.rawValue,
            amllEnabled ? "amll1" : "amll0",
            qqEnabled ? "qq1" : "qq0",
            kugouEnabled ? "kg1" : "kg0",
            lrclibEnabled ? "lr1" : "lr0",
            neteaseSupply ?? "-",
            qqSupply ?? "-",
            // fix178: the former custom-template segment
            // stays as a constant so canonical strings
            // (and therefore existing cache files) for
            // the surviving preferences are unchanged.
            "-",
        ].joined(separator: "|")
    }
}

nonisolated enum CyanicLyricsCacheHit: Sendable {
    case resolved(ResolvedLyrics)
    /// A confirmed-empty verdict inside its TTL: every
    /// attempted source answered empty and none failed.
    case negative
    case none
}

/// Two-level lyric cache (fix175): a 48-entry in-memory
/// LRU in front of JSON files under
/// `Caches/CyanicLyrics/v1/`. Negative entries (confirmed
/// empty) expire after 24 hours; pure-music verdicts are
/// stored as ordinary resolved results. All state is
/// guarded by one lock; disk reads and writes are small
/// synchronous JSON operations under the same lock.
nonisolated final class CyanicLyricsCache: @unchecked Sendable {
    static let memoryCapacity = 48
    static let negativeTTL: TimeInterval = 24 * 60 * 60
    /// Resolved entries expire so a wrong verdict (bad
    /// version match, a source that later gains TTML)
    /// cannot be served forever. Pure-music verdicts get
    /// the shorter fuse.
    static let resolvedTTL: TimeInterval = 30 * 24 * 60 * 60
    static let pureMusicTTL: TimeInterval = 7 * 24 * 60 * 60

    private enum Entry {
        case resolved(ResolvedLyrics, storedAt: Date)
        case negative(expiresAt: Date)
    }

    private let lock = NSLock()
    private var memory: [CyanicLyricsCacheKey: Entry] = [:]
    private var memoryOrder: [CyanicLyricsCacheKey] = []
    private let directory: URL
    /// 落盘计数：每 100 次写入触发一轮磁盘清扫
    /// （fix199，此前过期文件只在同键读取时删，
    /// 不再被读的条目永久滞留且无容量上限）。
    private var putsSinceSweep = 0

    /// 磁盘层容量上限：逐字歌词 JSON 单首数 KB–数十
    /// KB，50MB 约容数千首，超限按修改时间淘汰最旧。
    private static let diskBudgetBytes: Int64 = 50 * 1024 * 1024

    private static var defaultDirectory: URL {
        FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask
        )[0]
        .appendingPathComponent("CyanicLyrics", isDirectory: true)
        .appendingPathComponent("v1", isDirectory: true)
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? Self.defaultDirectory
    }

    // MARK: - Lookup

    func get(_ key: CyanicLyricsCacheKey) -> CyanicLyricsCacheHit {
        lock.lock()
        defer { lock.unlock() }
        if let entry = memory[key] {
            switch entry {
            case .resolved(let resolved, let storedAt):
                if Self.isFresh(resolved: resolved, storedAt: storedAt) {
                    touch(key)
                    return .resolved(resolved)
                }
                evict(key)
                removeFile(for: key)
            case .negative(let expiresAt):
                if expiresAt > Date() {
                    touch(key)
                    return .negative
                }
                evict(key)
            }
        }
        guard let dto = readDTO(for: key) else { return .none }
        if dto.isNegative {
            let expiresAt = Date(timeIntervalSince1970: dto.expiresAt ?? 0)
            guard expiresAt > Date() else {
                removeFile(for: key)
                return .none
            }
            insert(.negative(expiresAt: expiresAt), for: key)
            return .negative
        }
        guard let resolved = dto.resolvedLyrics else {
            removeFile(for: key)
            return .none
        }
        let storedAt = Date(timeIntervalSince1970: dto.storedAt)
        guard Self.isFresh(resolved: resolved, storedAt: storedAt) else {
            removeFile(for: key)
            return .none
        }
        insert(.resolved(resolved, storedAt: storedAt), for: key)
        return .resolved(resolved)
    }

    private static func isFresh(resolved: ResolvedLyrics, storedAt: Date) -> Bool {
        let ttl = resolved.isPureMusic ? pureMusicTTL : resolvedTTL
        return Date().timeIntervalSince(storedAt) < ttl
    }

    // MARK: - Store

    func put(_ resolved: ResolvedLyrics, for key: CyanicLyricsCacheKey) {
        lock.lock()
        defer { lock.unlock() }
        insert(.resolved(resolved, storedAt: Date()), for: key)
        writeDTO(CacheDTO(resolved: resolved, canonical: key.canonicalDescription), for: key)
        noteDiskWrite()
    }

    func putNegative(for key: CyanicLyricsCacheKey) {
        lock.lock()
        defer { lock.unlock() }
        let expiresAt = Date().addingTimeInterval(Self.negativeTTL)
        insert(.negative(expiresAt: expiresAt), for: key)
        writeDTO(
            CacheDTO(negativeExpiresAt: expiresAt, canonical: key.canonicalDescription),
            for: key
        )
        noteDiskWrite()
    }

    /// 落盘计数触发清扫（调用时持锁）：每 100 次写入
    /// 在后台跑一轮过期+容量清扫，写入路径零负担。
    /// fix200：清扫受数据缓存自动清理开关门控（关时
    /// 不自动删），并通知预算复查（节流在
    /// CacheMaintenance 内）。
    private func noteDiskWrite() {
        putsSinceSweep += 1
#if os(iOS)
        CacheMaintenance.noteDataCacheWrite()
#endif
        guard putsSinceSweep >= 100 else { return }
        putsSinceSweep = 0
        guard DataCacheSettings.autoCleanEnabled else { return }
        let directory = self.directory
        Task.detached(priority: .utility) {
            Self.sweepDisk(directory: directory)
        }
    }

    /// 启动维护入口（CacheMaintenance 调用）。
    static func sweepDiskCache() {
        sweepDisk(directory: defaultDirectory)
    }

    /// 磁盘清扫：先删超过最长 TTL（30 天）的条目，
    /// 再按修改时间从旧到新淘汰到容量上限内。内存层
    /// 命中的条目文件被删只多一次回源，不影响正确性。
    private nonisolated static func sweepDisk(directory: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-resolvedTTL)
        var entries: [(url: URL, modified: Date, size: Int64)] = []
        var total: Int64 = 0
        for file in files {
            let values = try? file.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let modified = values?.contentModificationDate ?? .distantPast
            let size = Int64(values?.fileSize ?? 0)
            if modified < cutoff {
                try? fm.removeItem(at: file)
                continue
            }
            entries.append((file, modified, size))
            total += size
        }
        guard total > diskBudgetBytes else { return }
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            if total <= diskBudgetBytes { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    // MARK: - Memory LRU (call with lock held)

    private func touch(_ key: CyanicLyricsCacheKey) {
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
    }

    private func insert(_ entry: Entry, for key: CyanicLyricsCacheKey) {
        memory[key] = entry
        touch(key)
        while memoryOrder.count > Self.memoryCapacity {
            let evicted = memoryOrder.removeFirst()
            memory.removeValue(forKey: evicted)
        }
    }

    private func evict(_ key: CyanicLyricsCacheKey) {
        memory.removeValue(forKey: key)
        memoryOrder.removeAll { $0 == key }
    }

    // MARK: - Disk (call with lock held)

    private func fileURL(for key: CyanicLyricsCacheKey) -> URL {
        directory.appendingPathComponent("\(stableHash(key.canonicalDescription)).json")
    }

    private func readDTO(for key: CyanicLyricsCacheKey) -> CacheDTO? {
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let dto = try? JSONDecoder().decode(CacheDTO.self, from: data),
              dto.version == CyanicLyricsCacheKey.pipelineVersion,
              dto.canonical == key.canonicalDescription else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return dto
    }

    private func writeDTO(_ dto: CacheDTO, for key: CyanicLyricsCacheKey) {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(dto)
            try data.write(to: fileURL(for: key), options: [.atomic])
        } catch {
            // The cache is best-effort: a failed write only
            // costs a refetch next time.
        }
    }

    private func removeFile(for key: CyanicLyricsCacheKey) {
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    /// FNV-1a 64-bit, hex-encoded. Stable across launches
    /// (unlike Hasher), so file names survive restarts.
    private func stableHash(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

// MARK: - On-disk DTO

private nonisolated struct CacheDTO: Codable {
    var version: String
    /// The cache key's canonical description, stored so a
    /// file-name hash collision can never serve another
    /// song's lyrics.
    var canonical: String
    var storedAt: TimeInterval
    var isNegative: Bool
    var expiresAt: TimeInterval?
    var source: String?
    var quality: Int?
    var isPureMusic: Bool?
    var plainText: String?
    /// fix178: pinned source that fell back to the
    /// automatic race, persisted so the source menu
    /// keeps naming the fallback on cache hits.
    /// Optional, so pre-fix178 files decode as nil.
    var manualFallbackFrom: String?
    var lines: [LineDTO]?

    init(resolved: ResolvedLyrics, canonical: String) {
        version = CyanicLyricsCacheKey.pipelineVersion
        self.canonical = canonical
        storedAt = Date().timeIntervalSince1970
        isNegative = false
        expiresAt = nil
        source = resolved.source.rawValue
        quality = resolved.quality.rawValue
        isPureMusic = resolved.isPureMusic
        plainText = resolved.plainText
        manualFallbackFrom = resolved.manualFallbackFrom?.rawValue
        lines = resolved.lines.map(LineDTO.init)
    }

    init(negativeExpiresAt: Date, canonical: String) {
        version = CyanicLyricsCacheKey.pipelineVersion
        self.canonical = canonical
        storedAt = Date().timeIntervalSince1970
        isNegative = true
        expiresAt = negativeExpiresAt.timeIntervalSince1970
        source = nil
        quality = nil
        isPureMusic = nil
        plainText = nil
        manualFallbackFrom = nil
        lines = nil
    }

    var resolvedLyrics: ResolvedLyrics? {
        guard !isNegative,
              let sourceRaw = source,
              let source = LyricSource(rawValue: sourceRaw),
              let qualityRaw = quality,
              let quality = LyricQuality(rawValue: qualityRaw),
              let lineDTOs = lines else {
            return nil
        }
        return ResolvedLyrics(
            source: source,
            quality: quality,
            lines: lineDTOs.map { $0.lyricLine },
            isPureMusic: isPureMusic ?? false,
            plainText: plainText,
            manualFallbackFrom: manualFallbackFrom.flatMap {
                LyricSource(rawValue: $0)
            }
        )
    }
}

private nonisolated struct LineDTO: Codable {
    var id: String
    var time: TimeInterval
    var duration: TimeInterval?
    var timingKind: String
    var text: String
    var syllables: [SyllableDTO]
    var romanization: String?
    var romanizationSyllables: [SyllableDTO]
    var translation: String?
    var agent: AgentDTO?
    var backgroundVocal: BackgroundVocalDTO?

    init(_ line: LyricLine) {
        id = line.id
        time = line.time
        duration = line.duration
        timingKind = line.timingKind == .precise ? "precise" : "lineSynchronized"
        text = line.text
        syllables = line.syllables.map(SyllableDTO.init)
        romanization = line.romanization
        romanizationSyllables = line.romanizationSyllables.map(SyllableDTO.init)
        translation = line.translation
        agent = line.agent.map(AgentDTO.init)
        backgroundVocal = line.backgroundVocal.map(BackgroundVocalDTO.init)
    }

    var lyricLine: LyricLine {
        LyricLine(
            id: id,
            time: time,
            duration: duration,
            timingKind: timingKind == "precise" ? .precise : .lineSynchronized,
            text: text,
            syllables: syllables.map { $0.lyricSyllable },
            romanization: romanization,
            romanizationSyllables: romanizationSyllables.map { $0.lyricSyllable },
            translation: translation,
            agent: agent?.lyricAgent,
            backgroundVocal: backgroundVocal?.lyricBackgroundVocal
        )
    }
}

private nonisolated struct SyllableDTO: Codable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
    var ruby: [RubyDTO]

    init(_ syllable: LyricSyllable) {
        text = syllable.text
        start = syllable.startTime
        end = syllable.endTime
        ruby = syllable.ruby.map(RubyDTO.init)
    }

    var lyricSyllable: LyricSyllable {
        LyricSyllable(
            text: text,
            startTime: start,
            endTime: end,
            ruby: ruby.map { $0.lyricRuby }
        )
    }
}

private nonisolated struct RubyDTO: Codable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval

    init(_ ruby: LyricRubySyllable) {
        text = ruby.text
        start = ruby.startTime
        end = ruby.endTime
    }

    var lyricRuby: LyricRubySyllable {
        LyricRubySyllable(text: text, startTime: start, endTime: end)
    }
}

private nonisolated struct AgentDTO: Codable {
    var id: String
    var name: String
    var kind: String
    var alignment: String

    init(_ agent: LyricAgent) {
        id = agent.identifier
        name = agent.displayName
        kind = agent.kind == .person ? "person" : "group"
        alignment = agent.alignment == .normal ? "normal" : "flipped"
    }

    var lyricAgent: LyricAgent {
        LyricAgent(
            identifier: id,
            displayName: name,
            kind: kind == "person" ? .person : .group,
            alignment: alignment == "normal" ? .normal : .flipped
        )
    }
}

private nonisolated struct BackgroundVocalDTO: Codable {
    var time: TimeInterval
    var duration: TimeInterval?
    var text: String
    var syllables: [SyllableDTO]
    var translation: String?
    var position: String

    init(_ vocal: LyricBackgroundVocal) {
        time = vocal.time
        duration = vocal.duration
        text = vocal.text
        syllables = vocal.syllables.map(SyllableDTO.init)
        translation = vocal.translation
        position = vocal.position == .beforePrimary ? "beforePrimary" : "afterPrimary"
    }

    var lyricBackgroundVocal: LyricBackgroundVocal {
        LyricBackgroundVocal(
            time: time,
            duration: duration,
            text: text,
            syllables: syllables.map { $0.lyricSyllable },
            translation: translation,
            position: position == "beforePrimary" ? .beforePrimary : .afterPrimary
        )
    }
}

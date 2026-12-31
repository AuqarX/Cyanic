import Foundation

/// 汽水指纹（真机 device_id / install_id）：用户自填，
/// 存宿主本机（UserDefaults），并写入汽水插件
/// `coda.storage` 约定键 `reportFingerprint`
/// {deviceID, installID}（插件前向兼容读取，双 16 位
/// 校验）。未填时上报照发但可能不入账，设置页明示。
enum QishuiFingerprintStore {
    private static let deviceIDKey = "cyanic.qishuiFingerprint.deviceID"
    private static let installIDKey = "cyanic.qishuiFingerprint.installID"
    /// 插件 storage 约定键（任务A 插件已前向兼容读取）。
    static let pluginStorageKey = "reportFingerprint"

    static var deviceID: String {
        UserDefaults.standard.string(forKey: deviceIDKey) ?? ""
    }

    static var installID: String {
        UserDefaults.standard.string(forKey: installIDKey) ?? ""
    }

    static var isComplete: Bool {
        isValid(deviceID) && isValid(installID)
    }

    /// 16 位纯数字校验（与插件侧双 16 位口径一致）。
    static func isValid(_ value: String) -> Bool {
        value.count == 16 && value.allSatisfy(\.isNumber)
    }

    /// 只留数字、封顶 16 位（粘贴过滤）。
    static func sanitized(_ value: String) -> String {
        String(value.filter(\.isNumber).prefix(16))
    }

    /// 保存并同步到插件 storage。两项都合法才写插件；
    /// 任一不合法只存宿主草稿并清插件键，避免半套指纹
    /// 被插件当真机指纹用。返回是否已同步到插件
    /// （插件未安装时 false，装上后下次保存/上报再同步）。
    @MainActor
    @discardableResult
    static func save(deviceID: String, installID: String) -> Bool {
        let device = sanitized(deviceID)
        let install = sanitized(installID)
        UserDefaults.standard.set(device, forKey: deviceIDKey)
        UserDefaults.standard.set(install, forKey: installIDKey)
        return syncToPlugin()
    }

    /// 把宿主存的指纹同步进插件 storage（上报前调用，
    /// 覆盖插件后装/清数据的情况）。
    @MainActor
    @discardableResult
    static func syncToPlugin() -> Bool {
        guard isComplete else {
            PluginManager.shared.writePluginStorageValue(
                nil, forSource: MusicProvider.qishui.rawValue,
                key: pluginStorageKey)
            return false
        }
        return PluginManager.shared.writePluginStorageValue(
            .object([
                "deviceID": .string(deviceID),
                "installID": .string(installID),
            ]),
            forSource: MusicProvider.qishui.rawValue,
            key: pluginStorageKey)
    }
}

/// 一段已结算的汽水上报段（宿主段会计的真实出声秒数，
/// 增量发送）。`id` 为段 ID：待补队列按它去重，
/// 已派发段永不重发（插件 reportPlayback 非幂等）。
struct QishuiReportSegment: Codable, Sendable {
    let id: UUID
    /// 汽水曲目原生 ID（数字串）。
    let trackID: String
    let title: String
    let artistNames: [String]
    let albumName: String
    let albumID: String?
    let coverURL: String?
    let durationSeconds: Int
    var seconds: Int
    let completed: Bool
    /// 本会话首段（派发前先发 start 事件）。
    let firstForSession: Bool
    var startSent: Bool
    let queuedAt: Date
    var attemptCount: Int
    var nextAttemptAt: Date
}

/// 汽水时长上报器：段结算后经插件 `reports@1.
/// reportPlayback` 派发（start + end 事件，end 的
/// progress = 本段秒数、duration = 曲目时长、
/// completed 恒 false，避免插件按整曲时长重复计；
/// 播完尾段 <5 秒时 completed=true 且 duration=本段
/// 秒数，绕插件 ≥5 秒门且秒数不放大）。
/// 失败入待补队列（落盘、退避、段 ID 去重），
/// 插件未装/未登录时段保留待补不丢、不假装已报。
@MainActor
final class QishuiDurationReporter {
    static let shared = QishuiDurationReporter()

    private static let pendingKey = "qishui.pendingReportSegments.v1"
    private static let enabledKey = "qishui.reportEnabled.v1"
    private static let todayKey = "qishui.reportToday.v1"
    private static let todayDateKey = "qishui.reportTodayDate.v1"
    private static let totalKey = "qishui.reportTotal.v1"
    private static let lastKey = "qishui.reportLastAt.v1"

    /// 听歌同步卡开关（默认开）；关时段保留待补不派发。
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }
    var todaySeconds: Int {
        UserDefaults.standard.string(forKey: Self.todayDateKey) == Self.todayStamp
            ? UserDefaults.standard.integer(forKey: Self.todayKey) : 0
    }
    var totalSeconds: Int { UserDefaults.standard.integer(forKey: Self.totalKey) }
    var lastReportedAt: Date? {
        let t = UserDefaults.standard.double(forKey: Self.lastKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }
    private static var todayStamp: String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
    }
    private func recordSent(seconds: Int) {
        let d = UserDefaults.standard
        let today = (d.string(forKey: Self.todayDateKey) == Self.todayStamp
            ? d.integer(forKey: Self.todayKey) : 0) + seconds
        d.set(today, forKey: Self.todayKey)
        d.set(Self.todayStamp, forKey: Self.todayDateKey)
        d.set(d.integer(forKey: Self.totalKey) + seconds, forKey: Self.totalKey)
        d.set(Date().timeIntervalSince1970, forKey: Self.lastKey)
    }
    private static let pendingLimit = 100
    private var pending: [QishuiReportSegment] = []
    private var loaded = false
    private var flushing = false

    private init() {}

    /// 入队一段并立即尝试派发（先落盘后发送，
    /// 进程死亡不丢账）。
    func reportSegment(_ segment: QishuiReportSegment) async {
        loadIfNeeded()
        guard segment.seconds > 0, !segment.trackID.isEmpty else { return }
        // 段 ID 去重：同段重复入队直接忽略。
        guard !pending.contains(where: { $0.id == segment.id }) else { return }
        var segment = segment
        // 同曲 <5 秒非播完尾段并入本段再发（插件
        // ≥5 秒门），旧尾段段 ID 随合并消解、不重发。
        let tails = pending.filter {
            $0.trackID == segment.trackID && $0.seconds < 5 && !$0.completed
        }
        if !tails.isEmpty {
            segment.seconds += tails.reduce(0) { $0 + $1.seconds }
            let tailIDs = Set(tails.map(\.id))
            pending.removeAll { tailIDs.contains($0.id) }
        }
        pending.append(segment)
        trimPending()
        persist()
        await flushPending(deadline: nil)
    }

    /// 待补队列冲刷（后台收尾共用 deadline 口径）。
    func flushPendingForTail(deadline: Date?) async {
        loadIfNeeded()
        await flushPending(deadline: deadline)
    }

    var pendingCount: Int {
        loadIfNeeded()
        return pending.count
    }

    private func flushPending(deadline: Date?) async {
        guard isEnabled, !flushing else { return }
        flushing = true
        defer { flushing = false }
        // 指纹先同步进插件 storage，插件本段即读到。
        QishuiFingerprintStore.syncToPlugin()
        let now = Date()
        for queued in pending where queued.nextAttemptAt <= now {
            if Task.isCancelled { break }
            if let deadline, Date() >= deadline { break }
            guard let index = pending.firstIndex(where: { $0.id == queued.id })
            else { continue }
            var segment = pending[index]
            // <5 秒的非播完尾段插件会丢弃：留在队列，
            // 与同曲下一段合并后再发（合并在入队侧的
            // 会话账本已保证增量，这里只等合并机会；
            // 超过一天仍孤零零则如实放弃并记日志）。
            if segment.seconds < 5, !segment.completed {
                if Date().timeIntervalSince(segment.queuedAt) > 86_400 {
                    pending.remove(at: index)
                    persist()
                    log(.info, "汽水上报尾段放弃",
                        "歌曲《\(segment.title)》\(segment.seconds) 秒尾段超过一天未合并，按插件 ≥5 秒门放弃")
                }
                continue
            }
            let sent = await dispatch(&segment)
            if sent {
                recordSent(seconds: segment.seconds)
                pending.removeAll { $0.id == segment.id }
                persist()
                log(.info, "汽水上报已派发",
                    "歌曲《\(segment.title)》\(segment.seconds) 秒（trackID=\(segment.trackID)，指纹\(QishuiFingerprintStore.isComplete ? "已填" : "未填，可能不入账")）")
            } else {
                segment.attemptCount += 1
                let delay = min(
                    60 * pow(2, Double(segment.attemptCount - 1)), 1_800)
                segment.nextAttemptAt = Date().addingTimeInterval(delay)
                if let current = pending.firstIndex(where: { $0.id == segment.id }) {
                    pending[current] = segment
                }
                persist()
                log(.warning, "汽水上报待补",
                    "歌曲《\(segment.title)》\(segment.seconds) 秒待补报（第 \(segment.attemptCount) 次失败，\(Int(delay)) 秒后重试；插件未装/未登录时段保留不丢）")
                // 插件不在场时整队都发不出去，不逐段空转。
                if PluginManager.shared.platform(for: .qishui) == nil { break }
            }
        }
    }

    /// 派发一段：首段先 start，end 恒发。
    /// 返回 end 是否被插件接受（reportPlayback 返回
    /// true）；start 失败不阻塞 end（插件 end 自带
    /// 曲目与秒数），但记 startSent 防待补重发 start。
    private func dispatch(_ segment: inout QishuiReportSegment) async -> Bool {
        guard let plugin = PluginManager.shared.platform(for: .qishui),
              plugin.hasSession else { return false }
        let track = Self.track(for: segment)
        if segment.firstForSession, !segment.startSent {
            // 最近播放写入（reports@1 recentPlay 此前宿主从未调用）。
            await plugin.recentPlay(track)
            segment.startSent = await plugin.reportPlayback(PluginPlaybackEvent(
                kind: .start, track: track, position: 0,
                progress: 0, duration: Double(segment.durationSeconds),
                completed: false, quality: nil))
            if let index = pending.firstIndex(where: { $0.id == segment.id }) {
                pending[index].startSent = segment.startSent
                persist()
            }
        }
        let tailFinish = segment.completed && segment.seconds < 5
        return await plugin.reportPlayback(PluginPlaybackEvent(
            kind: .end, track: track,
            position: Double(segment.seconds),
            progress: Double(segment.seconds),
            duration: Double(tailFinish
                ? segment.seconds
                : max(segment.durationSeconds, segment.seconds)),
            completed: tailFinish, quality: nil))
    }

    /// 构造汽水曲目事件的 Track：songmid 元数据即
    /// 汽水原生 ID，bridge.json 据此给插件 song.id。
    private static func track(for segment: QishuiReportSegment) -> Track {
        var metadata: [String: String] = [
            "songmid": segment.trackID,
            "source": "qs",
            "plugin_source": "qishui",
        ]
        if let albumID = segment.albumID, !albumID.isEmpty {
            metadata["albumId"] = albumID
        }
        let track = Track(
            id: PluginModelBridge.intID(segment.trackID),
            name: segment.title,
            artists: segment.artistNames.map {
                ArtistRef(id: 0, name: $0, picUrl: nil)
            },
            album: AlbumRef(
                id: segment.albumID.map(PluginModelBridge.intID) ?? 0,
                name: segment.albumName, picUrl: segment.coverURL),
            durationMS: segment.durationSeconds * 1_000,
            alias: [], transNames: [], fee: 0, mvID: 0, trackNo: 0,
            disc: nil, noCopyright: false, isCloud: false,
            embeddedPrivilege: nil, audioAvailability: .unknown)
        return track.withSource("qs", metadata: metadata)
    }

    // MARK: - Pending persistence

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = UserDefaults.standard.data(forKey: Self.pendingKey),
           let decoded = try? JSONDecoder().decode(
            [QishuiReportSegment].self, from: data) {
            pending = decoded
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: Self.pendingKey)
        }
    }

    private func trimPending() {
        guard pending.count > Self.pendingLimit else { return }
        let dropped = pending.count - Self.pendingLimit
        pending.removeFirst(dropped)
        log(.warning, "汽水待补队列修剪",
            "待补超过 \(Self.pendingLimit) 段，丢弃最旧 \(dropped) 段")
    }

    private func log(_ level: DiagnosticLogStore.Level,
                     _ message: String, _ detail: String) {
        DiagnosticLogStore.shared.append(
            level: level, category: "汽水时长上报",
            message: message, detail: detail, runCategory: .network)
    }
}

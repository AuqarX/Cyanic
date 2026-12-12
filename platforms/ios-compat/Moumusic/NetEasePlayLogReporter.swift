import Combine
import Foundation

/// 把真实播放时长上报给网易云，让官方「累计听歌时长」正常增长。
///
/// ## 为什么需要它
/// 网易云的总时长只认服务端收到的 `weblog` 播放记录。
/// `ListeningStatsStore` 只是本机计数，从来不会发出去，所以：
/// - 官方那边看不到这台设备听了多久；
/// - 官方「今日」在 0 点归零，看起来就像「第二天数据被清掉了」；
/// - 累计总时长永远不涨。
///
/// ## 工作方式
/// 播放中按真实经过时间累计（暂停 / 缓冲不计），按会话分段结算：
/// - 长播每 `checkpointSeconds` 秒结算一次；
/// - 暂停后延迟 `pauseSettleDelay` 秒结算（避免拖进度条造成碎片）；
/// - 切歌、进后台、整首播完时立即结算。
///
/// 每次结算产生一条 `weblog`，`time` 就是这一段实际播放的秒数，服务端按它累加。
/// 上报失败的记录会落盘，下次启动或下次结算时自动补报，不丢数据。
///
/// 只有 `source == .netease` 的歌会上报——QQ / 酷狗 / 酷我 / 咪咕的歌在网易云没有对应 id。
@MainActor
final class NetEasePlayLogReporter {
    static let shared = NetEasePlayLogReporter()

    // MARK: - 可调参数

    /// 单次结算的最短播放秒数。太短的会被服务端当脏数据，也容易污染「最近播放」。
    private let minimumSettleSeconds: Double = 30
    /// 长播中每隔多少秒结算一次，防止 app 被杀导致整段丢失。
    private let checkpointSeconds: Double = 180
    /// 暂停后延迟结算，避免缓冲抖动 / 拖进度条产生碎片记录。
    private let pauseSettleDelay: TimeInterval = 4
    /// 未成功上报的队列上限。
    private let pendingLimit = 200
    /// 默认上报码率（Song 模型没有码率字段，320k 是服务端常见值，不影响时长累计）。
    private let defaultBitrate = 320_000

    // MARK: - 运行时状态

    private weak var player: PlayerManager?
    private var bag = Set<AnyCancellable>()

    private var sessionSong: Song?
    /// 当前会话已累计、尚未上报的秒数
    private var pendingSeconds: Double = 0
    /// 计时锚点（systemUptime），用来算真实经过时间，不受系统时间跳变影响
    private var anchor: TimeInterval?
    private var checkpointTimer: Timer?
    private var settleWorkItem: DispatchWorkItem?
    private var isFlushing = false
    private var didAttach = false

    private let pendingKey = "beans.netease.playlog.pending.v1"
    private let defaults = UserDefaults.standard

    private init() {}

    // MARK: - 挂载

    /// 在 app 启动时调用一次：`NetEasePlayLogReporter.shared.attach(player)`
    func attach(_ player: PlayerManager) {
        guard !didAttach else { return }
        didAttach = true
        self.player = player

        // 接手当前已经在播的歌，避免启动瞬间漏计
        sessionSong = player.currentSong
        if player.isPlaying, sessionSong?.source == .netease {
            startTiming()
        }

        player.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                Task { @MainActor in self?.handlePlayingChange(playing) }
            }
            .store(in: &bag)

        Publishers.CombineLatest(player.$queue, player.$currentIndex)
            .map { queue, index -> Song? in
                guard queue.indices.contains(index) else { return nil }
                return queue[index]
            }
            .removeDuplicates { a, b in
                (a?.identityKey ?? "") == (b?.identityKey ?? "")
            }
            .sink { [weak self] song in
                Task { @MainActor in self?.handleTrackChange(to: song) }
            }
            .store(in: &bag)

        // 补报上次没发出去的记录
        Task { await flushPendingQueue() }
    }

    /// 立即结算当前这段（进后台 / 退出播放器时调）。
    func flushNow() {
        settleNow(ended: false)
    }

    // MARK: - 播放状态

    private func handlePlayingChange(_ playing: Bool) {
        guard sessionSong?.source == .netease else { return }

        if playing {
            settleWorkItem?.cancel()
            settleWorkItem = nil
            startTiming()
        } else {
            // 先把这一段收进 pending，再延迟结算
            accumulate()
            stopTimer()
            anchor = nil

            settleWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor in self?.settleNow(ended: false) }
            }
            settleWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + pauseSettleDelay, execute: item)
        }
    }

    private func handleTrackChange(to song: Song?) {
        let newKey = song?.identityKey ?? ""
        let oldKey = sessionSong?.identityKey ?? ""
        guard newKey != oldKey else { return }

        // 上一首收尾（切歌时如果正好在结尾，按「播完」记）
        settleNow(ended: songEndedNaturally())

        sessionSong = song
        pendingSeconds = 0
        anchor = nil
        stopTimer()

        if song?.source == .netease, player?.isPlaying == true {
            startTiming()
        }
    }

    // MARK: - 计时

    private func startTiming() {
        guard anchor == nil else { return }
        anchor = ProcessInfo.processInfo.systemUptime
        checkpointTimer?.invalidate()
        checkpointTimer = Timer.scheduledTimer(withTimeInterval: checkpointSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkpoint() }
        }
    }

    private func stopTimer() {
        checkpointTimer?.invalidate()
        checkpointTimer = nil
    }

    /// 把锚点到现在这段时间累加进 pending。
    private func accumulate() {
        guard let anchor else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delta = now - anchor
        self.anchor = now
        // 过滤异常跳变（设备休眠、系统时间被改）
        guard delta > 0, delta < 6 * 3600 else { return }
        pendingSeconds += delta
    }

    private func checkpoint() {
        accumulate()
        guard pendingSeconds >= minimumSettleSeconds else { return }
        settleNow(ended: false)
    }

    /// 当前这首是否已经自然播放到结尾。
    private func songEndedNaturally() -> Bool {
        guard let song = sessionSong, song.duration > 1, let player else { return false }
        return player.progress >= song.duration - 3
    }

    // MARK: - 结算 / 入队

    private func settleNow(ended: Bool) {
        settleWorkItem?.cancel()
        settleWorkItem = nil

        accumulate()

        guard let song = sessionSong, song.source == .netease else {
            pendingSeconds = 0
            anchor = nil
            stopTimer()
            return
        }

        let seconds = Int(pendingSeconds.rounded())
        pendingSeconds = 0

        if player?.isPlaying == true {
            anchor = ProcessInfo.processInfo.systemUptime
        } else {
            anchor = nil
            stopTimer()
        }

        guard seconds >= Int(minimumSettleSeconds) else { return }

        let duration = max(Int(song.duration.rounded()), seconds)
        let record = PendingPlayLog(
            songId: song.id,
            seconds: seconds,
            duration: duration,
            bitrate: defaultBitrate,
            playEnded: ended,
            createdAt: Date().timeIntervalSince1970,
            attempts: 0
        )
        enqueue(record)
        BeansLogger.shared.log("听歌时长入队：songId=\(song.id) \(seconds)s", level: .debug)
        Task { await flushPendingQueue() }
    }

    // MARK: - 队列持久化

    private struct PendingPlayLog: Codable {
        var songId: Int
        var seconds: Int
        var duration: Int
        var bitrate: Int
        var playEnded: Bool
        var createdAt: TimeInterval
        var attempts: Int
    }

    private func loadPending() -> [PendingPlayLog] {
        guard let data = defaults.data(forKey: pendingKey),
              let list = try? JSONDecoder().decode([PendingPlayLog].self, from: data) else {
            return []
        }
        return list
    }

    private func savePending(_ list: [PendingPlayLog]) {
        let trimmed = Array(list.suffix(pendingLimit))
        if let data = try? JSONEncoder().encode(trimmed) {
            defaults.set(data, forKey: pendingKey)
        }
    }

    private func enqueue(_ record: PendingPlayLog) {
        var list = loadPending()
        list.append(record)
        savePending(list)
    }

    private func flushPendingQueue() async {
        guard !isFlushing else { return }
        guard let uid = currentUID() else { return }

        var list = loadPending()
        guard !list.isEmpty else { return }

        isFlushing = true
        defer { isFlushing = false }

        var remaining: [PendingPlayLog] = []
        for var record in list {
            do {
                try await NetEaseAPI.shared.reportPlayLog(
                    songId: record.songId,
                    playedSeconds: record.seconds,
                    durationSeconds: record.duration,
                    bitrate: record.bitrate,
                    uid: uid,
                    playEnded: record.playEnded
                )
                BeansLogger.shared.log("听歌时长已上报：songId=\(record.songId) \(record.seconds)s", level: .debug)
            } catch {
                record.attempts += 1
                BeansLogger.shared.log("听歌时长上报失败：songId=\(record.songId) \(error.localizedDescription)", level: .warn)
                // 连续失败 5 次就丢掉，避免死记录一直堵在队头
                if record.attempts < 5 {
                    remaining.append(record)
                }
            }
            // 错开请求，避免连续上报触发风控
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        savePending(remaining)
    }

    private func currentUID() -> String? {
        guard let data = defaults.data(forKey: "beans.user"),
              let user = try? JSONDecoder().decode(NetEaseUser.self, from: data) else {
            return nil
        }
        return String(user.uid)
    }
}

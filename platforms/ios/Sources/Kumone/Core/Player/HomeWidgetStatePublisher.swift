#if os(iOS)
import AVFoundation
import Foundation
import Observation
import Security
import WidgetKit

/// 桌面播放器小组件状态发布器（fix187）。
///
/// 挂在 PlayerService 现有系统面同步点（播放态翻转、系统面推送、
/// seek 重锚、曲目封面管线、冷启动恢复落定），签名变化才写共享区
/// 并刷新 timeline，不新开高频路径、不动播放链。共享 JSON 键名与
/// `NowPlayingWidgetShared.swift` 的 `NowPlayingWidgetState` 一一对应，
/// 两侧须同步修改。
@MainActor
final class HomeWidgetStatePublisher {
    static let shared = HomeWidgetStatePublisher()

    private var lastSignature: String?
    // fix249-C ⑤：publish 封面指纹缓存（trackKey +
    // count + 缓冲地址，并持有 Data 防地址复用误
    // 判，与 LA 控制器同口径）。每歌词行 publish
    // 不再对整份 1000 档封面跑 FNV 全量哈希，同一
    // Data（COW 同缓冲）直接复用，换图/换曲重算。
    private var artworkFingerprintCache: (
        trackKey: String, data: Data, address: Int,
        fingerprint: String)?
    private var lastTrackKey: String?
    private var lastIsPlaying = false
    private var lastArtworkFingerprint: String?
    private var anchorElapsed: TimeInterval = 0
    private var anchorDate = Date.distantPast
    private var didLogGroupResolution = false
    private var lastLoggedProbes: [String: String] = [:]
    // fix202：探针回读节流锚点（见 publish 内节流说明）。
    private var lastProbeReadDate = Date.distantPast
    // fix192：路由变化时用最近一次发布参数重发（输出胶囊跟随
    // 系统音频路由，不等下一次播放态发布）。
    private var lastTrack: Track?
    private var lastNext: Track?
    private var lastArtworkData: Data?
    private var lastDuration: TimeInterval = 0
    // fix245：锚点推进速率（本体 timelineEffectiveRate
    // 同口径，出声=倍速、缓冲/暂停=0）。lastRate 供
    // 心跳/重发拼 payload，lastFlushedRate 供硬变更
    // 判定（速率翻转即时 reload，不等心跳）。
    private var lastRate: Double = 0
    private var lastFlushedRate: Double = 0
    // fix241-C ①：心跳瘦身缓存——上次全量 publish
    // 算好的签名分量与原始音量，心跳拍直接拼签名
    // 与 payload，不再跑 publish 前半程（封面指纹
    // 全量哈希、收藏判定、路由/音量读取、探针读）。
    // 路由/音量/收藏变化各自有 republishCached 全量
    // 路径刷新本缓存，心跳用缓存值不丢变化。
    private var lastSignatureParts: (
        fingerprint: String, platform: String?,
        isFavorite: Bool, routeKind: String,
        routeName: String, volume: Double,
        volumeQuantized: String)?
    // fix241-C ①：扩展探针确认过的候选 group——
    // 探针文件由扩展写入其容器，读到探针即证明
    // 扩展读的是该候选；确认后状态/封面只写该
    // 候选（终局 ok 时 5 候选双写降为 1 候选
    // 双写），未确认前维持全候选冗余保重签容错。
    private var confirmedGroupID: String?
    private var routeObserver: NSObjectProtocol?
    private var volumeObservation: NSKeyValueObservation?
    // fix222 面 C：300ms reload 合并窗（电池报告
    // §3.1-3）。软变更（音量量化步、路由、下一首、
    // 纯锚点重锚）在窗内只保留最新一份待发，窗尾
    // 一次 flush；硬变更（切歌、播放态、封面指纹、
    // 收藏、seek 跳变）即时 flush，不等窗（星星
    // 即时翻、三键状态不延迟）。lastFlushed* 记录
    // 上次真正落盘的签名分量，供硬/软判定。
    private var lastFlushDate = Date.distantPast
    private var lastFlushedTrackKey: String?
    private var lastFlushedIsPlaying = false
    private var lastFlushedFingerprint: String?
    private var lastFlushedIsFavorite = false
    private var pendingFlush: PendingFlush?
    private var pendingFlushTask: Task<Void, Never>?

    private struct PendingFlush {
        let signature: String
        let payloadData: Data
        let fingerprint: String
        let artworkData: Data?
        let trackKey: String
        let trackName: String
        let isPlaying: Bool
        let isFavorite: Bool
        let rate: Double
        // fix221：心跳写只刷新共享区新鲜度，不重载
        // timeline、不刷发布日志。
        let suppressReload: Bool
    }

    // fix221：播放中心跳——稳态播放时签名守卫挡住重写，
    // updatedEpoch 停在起播时刻，App 被划掉后台后小组件
    // 无从分辨「活着但安静」与「已死」、进度按
    // timerInterval 假跑到曲终。心跳每 10 秒重锚重写状态
    // 刷新 updatedEpoch（不触发 timeline 重载，小组件
    // 按新鲜度截止 policy 自行重读）；周期与扩展侧
    // NowPlayingWidgetState.heartbeatInterval 同口径，
    // 两侧须同步修改。
    // fix234：30→15，与扩展侧新鲜度窗 40 秒配套，
    // 划掉后台后冻结时限约 40 秒（旧口径约 75–105 秒）。
    private static let heartbeatInterval: TimeInterval = 30
    private var heartbeatTask: Task<Void, Never>?
    // fix244：心跳写失败重试防重入 + 安全 reload
    // 拍计数（见 heartbeatTick 尾）。
    private var heartbeatRetryScheduled = false
    private var heartbeatBeatCount = 0

    private init() {
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in
                self?.republishCached()
            }
        }
        // fix192：系统音量变化（硬件键/控制中心）时重发，
        // 超大尺寸显示型音量条跟随。KVO 在会话激活时回调。
        volumeObservation = AVAudioSession.sharedInstance()
            .observe(\.outputVolume, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    self?.republishCached()
                }
            }
        observePlatformSwitch()
    }

    /// 切平台刷新收藏态（第 5 项补充）：收藏判定按当前
    /// 平台取数（播放页星星已随 d8f2af1 修），但切平台
    /// 本身不改收藏存储、不触发任何既有发布点，小组件
    /// 星星（payload isFavorite）与心跳缓存分量会停在
    /// 旧平台口径。故与路由/音量观察同口径追踪
    /// homeRecommendationMode/Platform，变化即用最近
    /// 一次发布参数重发：publish 内按新平台重算
    /// isFavorite 并刷新 lastSignatureParts（心跳随之
    /// 用新值），签名含收藏态、变化即硬 flush +
    /// reloadTimelines，两平台收藏态相同则签名守卫
    /// 吞掉。切平台连写 mode + platform 两步：首步
    /// 消费追踪并排 Task，次步同轮完成，Task 执行时
    /// 已是终态，只重发一次。与 NowPlayingManager
    /// 侧经 PlayerService 的重发重复时，签名守卫去重。
    private func observePlatformSwitch() {
        withObservationTracking {
            _ = SettingsManager.shared.homeRecommendationMode
            _ = SettingsManager.shared.homeRecommendationPlatform
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.republishCached()
                self.observePlatformSwitch()
            }
        }
    }

    /// 当前音频输出路由（fix192 输出胶囊数据源）：AirPlay 显示
    /// 「AirPlay」、蓝牙/有线耳机显示设备名、扬声器显示
    /// 「iPhone」，其余输出显示端口名。
    private static func currentRoute() -> (kind: String, name: String) {
        guard let output = AVAudioSession.sharedInstance()
            .currentRoute.outputs.first else {
            return ("speaker", "iPhone")
        }
        switch output.portType {
        case .airPlay:
            return ("airplay", "AirPlay")
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            return ("bluetooth", output.portName)
        case .headphones:
            return ("headphones", output.portName)
        case .builtInSpeaker, .builtInReceiver:
            return ("speaker", "iPhone")
        default:
            return ("other", output.portName)
        }
    }

    /// 歌曲平台来源键（fix192 平台图标）：归一口径与
    /// Track.normalizedForLXPlayback 一致；wy/tx/kg/kw 之外
    /// （本地/LX 无归属、已删平台存量）返回 nil 不显示图标。
    private static func platformKey(for track: Track) -> String? {
        let metadataSource = track.sourceMetadata["source"]
        let rawValue = track.source ?? metadataSource
        let raw = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "163", "netease", "neteasecloudmusic", "netease-cloud-music",
             "cloudmusic", "wy":
            return "wy"
        case "qq", "qqmusic", "qq-music", "tx":
            return "tx"
        case "kg", "kugou":
            return "kg"
        case "kw", "kuwo":
            return "kw"
        default:
            return nil
        }
    }

    private func republishCached() {
        guard let track = lastTrack else { return }
        let elapsed = anchorElapsed
            + Date().timeIntervalSince(anchorDate) * lastRate
        publish(track: track, isPlaying: lastIsPlaying,
                duration: lastDuration, elapsed: elapsed,
                rate: lastRate,
                artworkData: lastArtworkData, next: lastNext,
                reanchor: true)
    }

    // MARK: - 播放中心跳（fix221）

    private func startHeartbeatIfNeeded() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                // fix244：心跳 15→10 秒、tolerance
                // 5→1 秒。旧口径最坏拍距 20 秒，
                // 后台定时器被系统节流再晚一拍即
                // 超 40 秒新鲜度窗误判 stale，小组件
                // 无故暂停（用户 2026-12-22 11:42
                // 实测，App 一直在播放）。新口径
                // 最坏拍距 11 秒，窗内至少落 3 拍。
                try? await Task.sleep(
                    for: .seconds(Self.heartbeatInterval),
                    tolerance: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                await self.heartbeatTick()
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    /// 心跳一拍：重锚重写状态刷新 updatedEpoch。写共享区
    /// 但不 reloadTimelines——小组件 timeline 已按新鲜度
    /// 截止排好重读，重载只留给真实状态变化（切歌/暂停/
    /// seek/收藏），心跳不额外唤醒扩展渲染。
    private func heartbeatTick() {
        guard lastIsPlaying, let track = lastTrack else {
            stopHeartbeat()
            return
        }
        // fix244：签名分量未就绪（首帧 publish 未
        // 落定）只跳过本拍，不杀心跳——旧口径停
        // 心跳后要等下一次 publish 才重启，期间
        // updatedEpoch 停走误判 stale。
        guard let parts = lastSignatureParts else { return }
        // fix241-C ① 心跳瘦身：只重锚 + 拼 payload +
        // 写已确认候选，不跑 publish 前半程（指纹
        // 哈希/收藏/路由/探针读全跳过）、不 reload
        // timeline、不刷发布日志。签名按 publish 同
        // 口径用缓存分量拼并消费，下一次真实 publish
        // 不因锚点已推进而误判签名变化多刷一轮。
        let now = Date()
        // fix245：心跳锚点回读本体真实位置，不再靠
        // 自身锚点 1x 外推——旧口径缓冲/倍速/引擎
        // 漂移全累积进小组件进度，与播放页分叉。
        // estimatedPlaybackTime 读外推时钟（位置环
        // 100ms 喂入、零引擎查询），与播放页进度同源；
        // 速率读 timelineEffectiveRate 同口径。心跳
        // 频次不变（10 秒），回读零新增唤醒。
        let bodyElapsed = PlayerService.shared.estimatedPlaybackTime(at: now)
        // 拖动进度预览期本体位置冻结在预览点，速率
        // 同归零，防心跳误判漂移逐拍 reload。
        let bodyRate = PlayerService.shared.isScrubbing
            ? 0 : PlayerService.shared.timelineEffectiveRate
        let extrapolated = anchorElapsed
            + now.timeIntervalSince(anchorDate) * lastRate
        let drift = abs(bodyElapsed - extrapolated)
        let rateChanged = abs(bodyRate - lastRate) > 0.001
        let clampedElapsed = min(
            max(bodyElapsed, 0),
            lastDuration > 0 ? lastDuration : max(bodyElapsed, 0))
        anchorElapsed = clampedElapsed
        anchorDate = now
        lastRate = bodyRate
        var payload: [String: Any] = [
            "trackKey": track.playbackKey,
            "title": track.name,
            "artist": track.artistNames,
            "album": track.album.name,
            "isPlaying": true,
            "duration": lastDuration,
            "anchorElapsed": anchorElapsed,
            "anchorEpoch": anchorDate.timeIntervalSince1970,
            "rate": bodyRate,
            "artworkFingerprint": parts.fingerprint,
            "updatedEpoch": now.timeIntervalSince1970,
            "isFavorite": parts.isFavorite,
            "routeKind": parts.routeKind,
            "routeName": parts.routeName,
            "volume": parts.volume
        ]
        if let platform = parts.platform {
            payload["platform"] = platform
        }
        if let next = lastNext {
            payload["nextTitle"] = next.name
            payload["nextArtist"] = next.artistNames
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload) else { return }
        // 待发软快照已被本拍更新的锚点取代，作废防
        // 窗尾把旧锚点写回。
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        pendingFlush = nil
        let writtenTargets = writeStateToCandidates(data)
        guard writtenTargets > 0 else {
            logPublishFailure(
                "心跳无可写 App Group 候选（\(track.name)）")
            // fix244：写失败 2 秒后重试一拍，不等
            // 下个 10 秒周期，防单次写失败叠加
            // 节流延迟超新鲜度窗。
            if !heartbeatRetryScheduled {
                heartbeatRetryScheduled = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self else { return }
                    self.heartbeatRetryScheduled = false
                    if self.lastIsPlaying {
                        self.heartbeatTick()
                    }
                }
            }
            return
        }
        // fix249-C ②：签名去锚点（与 publish 同
        // 口径同步）——心跳直写后下一次 publish
        // 不因锚点推进误判签名变化多刷 reload。
        lastSignature = [
            track.playbackKey,
            "1",
            parts.fingerprint,
            lastNext?.playbackKey ?? "",
            String(format: "%.3f", bodyRate),
            String(format: "%.1f", lastDuration),
            parts.platform ?? "",
            parts.isFavorite ? "1" : "0",
            parts.routeKind + ":" + parts.routeName,
            parts.volumeQuantized
        ].joined(separator: "|")
        lastFlushDate = now
        lastFlushedRate = bodyRate
        // fix245：漂移 >1 秒或速率翻转（缓冲进出/
        // 倍速变化漏发）本拍即 reload 纠正，小组件
        // 与本体差收敛到 ≤1 秒；正常稳态不 reload。
        // 耗电抵消（用户 11:47 硬约束净增 ≤0）：
        // 纠正 reload 重置安全 reload 计数、替代
        // 下一次安全 reload，且安全 reload 由每
        // 12 拍（120 秒）放宽到每 24 拍（240 秒）
        // 减半——稳态 reload 频次净减，异常纠正
        // 由减半额度覆盖。心跳写频次不变。
        heartbeatBeatCount += 1
        if drift > 1 || rateChanged {
            heartbeatBeatCount = 0
            WidgetCenter.shared.reloadTimelines(
                ofKind: Self.widgetKind)
        } else if heartbeatBeatCount >= 24 {
            heartbeatBeatCount = 0
            WidgetCenter.shared.reloadTimelines(
                ofKind: Self.widgetKind)
        }
    }

    /// 发布当前播放状态。`track` 为 nil 时保留上一份快照
    /// （小组件空态显示上次那首、点按续播）。
    func publish(track: Track?, isPlaying: Bool, duration: TimeInterval,
                 elapsed: TimeInterval, rate: Double,
                 artworkData: Data?,
                 next: Track?, reanchor: Bool) {
        guard let track else { return }
        let now = Date()
        // fix241-C ①：心跳已走 heartbeatTick 直写，
        // 不再经 publish；真实发布恒 reload。
        let suppressReload = false
        // NaN/无穷会让 JSONSerialization 整包失败：先净化再算签名，
        // 否则一次坏值会让本曲所有发布静默丢失。
        let safeElapsed = elapsed.isFinite ? max(elapsed, 0) : 0
        let rawDuration = duration > 0 ? duration : track.duration
        let effectiveDuration = rawDuration.isFinite ? max(rawDuration, 0) : 0
        let clampedElapsed = min(safeElapsed,
                                 effectiveDuration > 0 ? effectiveDuration : safeElapsed)
        // fix245：速率净化——非有限/负值按 0（冻结），
        // 暂停态恒 0，与本体 timelineEffectiveRate 同口径。
        let safeRate = (isPlaying && rate.isFinite) ? max(rate, 0) : 0

        // fix222 面 C：seek 跳变判定（硬变更）——同曲
        // 同播放态下，新位置与旧锚点外推位置差 >1.5s
        // 即 seek；republishCached 的重锚位置就是外推
        // 值，差≈0，不误判。须在锚点更新前取旧值。
        let extrapolatedElapsed = anchorElapsed
            + now.timeIntervalSince(anchorDate) * lastRate
        let isSeekJump = track.playbackKey == lastTrackKey
            && isPlaying == lastIsPlaying
            && abs(clampedElapsed - extrapolatedElapsed) > 1.5
        // fix245：漂移纠正——非重锚发布（歌词行同步点）
        // 携带的本体位置与锚点外推差 >1 秒时强制重锚，
        // 锚点不再靠硬事件才纠正；差 ≤1 秒维持旧锚点
        // 不打扰自走（签名守卫照常吞掉）。
        let isDriftCorrection = track.playbackKey == lastTrackKey
            && abs(clampedElapsed - extrapolatedElapsed) > 1
        // fix249-C ②：显式重锚且锚点实移 >0.5 秒
        // （暂停态小 seek 落地等，速率/播放态均未
        // 变、签名去锚点后无分量变化）仍须落盘
        // reload 保同步 ≤1 秒；republishCached 的
        // 重锚位置即外推值、实移≈0，不触发。
        let isExplicitReanchorMove = reanchor
            && track.playbackKey == lastTrackKey
            && abs(clampedElapsed - extrapolatedElapsed) > 0.5

        if reanchor || track.playbackKey != lastTrackKey
            || isPlaying != lastIsPlaying
            || abs(safeRate - lastRate) > 0.001
            || isDriftCorrection {
            anchorElapsed = clampedElapsed
            anchorDate = now
        }
        lastRate = safeRate
        lastTrackKey = track.playbackKey
        lastIsPlaying = isPlaying
        lastTrack = track
        lastNext = next
        lastArtworkData = artworkData
        lastDuration = effectiveDuration
        // fix221：心跳随播放态启停（签名守卫之前，暂停
        // 发布即使签名未变也停心跳）。
        if isPlaying {
            startHeartbeatIfNeeded()
        } else {
            stopHeartbeat()
        }

        let fingerprint = cachedArtworkFingerprint(
            trackKey: track.playbackKey, data: artworkData)
        let platform = Self.platformKey(for: track)
        let isFavorite = TrackFavoriteAction.isLiked(track)
        let route = Self.currentRoute()
        let volume = Double(AVAudioSession.sharedInstance().outputVolume)
        // fix249-C ②：签名去锚点——剔除
        // anchorElapsed/anchorEpoch 两分量。旧口径
        // 每歌词行 publish 锚点必变、签名必变，
        // 稳态播放逐行落盘 + reloadTimelines；
        // 去锚点后稳态签名不变由守卫吞掉，锚点
        // 新鲜度由 10 秒心跳直写维持（40 秒窗
        // 不变）。seek/漂移/显式重锚实移走下方
        // 守卫旁路 + 硬 flush，时序不动。
        let signature = [
            track.playbackKey,
            isPlaying ? "1" : "0",
            fingerprint,
            next?.playbackKey ?? "",
            String(format: "%.3f", safeRate),
            String(format: "%.1f", effectiveDuration),
            platform ?? "",
            isFavorite ? "1" : "0",
            route.kind + ":" + route.name,
            // fix222 面 C：签名音量精度 0.01→0.05（电池
            // 报告 §3.1-3）——签名按 0.05 步量化， payload
            // 仍带原始音量，量化步内滑动不触发 reload，
            // 落盘时音量条取最新原始值。
            String(format: "%.2f", (volume / 0.05).rounded() * 0.05)
        ].joined(separator: "|")
        // fix241-C ①：缓存签名分量供心跳直写拼签名。
        lastSignatureParts = (
            fingerprint: fingerprint,
            platform: platform,
            isFavorite: isFavorite,
            routeKind: route.kind,
            routeName: route.name,
            volume: volume,
            volumeQuantized: String(
                format: "%.2f",
                (volume / 0.05).rounded() * 0.05))
        // 探针回读在签名守卫之前：停播后最后一首的探针也能进日志。
        // fix202 节流：原每行歌词的 publish 都遍历全部候选
        // group 读探针文件（后台同样，约 0.2–0.5Hz 的磁盘
        // 唤醒）；回读降到至多每 10 秒一次，探针内容变化
        // 仍会在下一次 publish 的节流窗后进日志，诊断
        // 语义不变、只晚 ≤10 秒。
        // fix241-C ① 探针读降频：已确认候选后探针
        // 只剩诊断价值，10 秒降到 60 秒且只读已确认
        // 候选；未确认时维持 10 秒全候选读，尽快
        // 确认扩展实际读取的候选。
        let probeInterval: TimeInterval =
            confirmedGroupID == nil ? 10 : 60
        if now.timeIntervalSince(lastProbeReadDate) >= probeInterval {
            lastProbeReadDate = now
            logExtensionProbeIfChanged()
        }
        // fix249-C ②：seek 跳变/漂移纠正/显式重
        // 锚实移即使签名未变也放行（硬 flush 在
        // 下方判定，seek 时序与改前一致）。
        guard signature != lastSignature
            || isSeekJump
            || isDriftCorrection
            || isExplicitReanchorMove else {
            // fix222 面 C：状态已回到上次落盘签名（如
            // 音量滑回原量化步），待发快照作废，避免
            // 窗尾把中间态写成最终态。
            pendingFlushTask?.cancel()
            pendingFlushTask = nil
            pendingFlush = nil
            return
        }

        var payload: [String: Any] = [
            "trackKey": track.playbackKey,
            "title": track.name,
            "artist": track.artistNames,
            "album": track.album.name,
            "isPlaying": isPlaying,
            "duration": effectiveDuration,
            "anchorElapsed": anchorElapsed,
            "anchorEpoch": anchorDate.timeIntervalSince1970,
            "rate": safeRate,
            "artworkFingerprint": fingerprint,
            "updatedEpoch": now.timeIntervalSince1970,
            "isFavorite": isFavorite,
            "routeKind": route.kind,
            "routeName": route.name,
            "volume": volume
        ]
        if let platform {
            payload["platform"] = platform
        }
        if let next {
            payload["nextTitle"] = next.name
            payload["nextArtist"] = next.artistNames
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            logPublishFailure("状态序列化失败（\(track.name)）")
            return
        }

        // fix222 面 C：300ms 合并窗。硬变更即时 flush；
        // 软变更距上次 flush 不足 300ms 时只更新待发
        // 快照，窗尾由定时任务一次落盘 + reload。
        let pending = PendingFlush(
            signature: signature,
            payloadData: data,
            fingerprint: fingerprint,
            artworkData: artworkData,
            trackKey: track.playbackKey,
            trackName: track.name,
            isPlaying: isPlaying,
            isFavorite: isFavorite,
            rate: safeRate,
            suppressReload: suppressReload)
        // fix245：速率翻转（缓冲进出/倍速）与漂移纠正
        // 同为硬变更即时 flush+reload，不等合并窗/心跳。
        let isHardChange = isSeekJump
            || isDriftCorrection
            || isExplicitReanchorMove
            || pending.trackKey != lastFlushedTrackKey
            || pending.isPlaying != lastFlushedIsPlaying
            || pending.fingerprint != lastFlushedFingerprint
            || pending.isFavorite != lastFlushedIsFavorite
            || abs(pending.rate - lastFlushedRate) > 0.001
        if isHardChange || now.timeIntervalSince(lastFlushDate) >= 0.3 {
            pendingFlushTask?.cancel()
            pendingFlushTask = nil
            pendingFlush = nil
            flush(pending)
        } else {
            pendingFlush = pending
            if pendingFlushTask == nil {
                let delay = max(0.3 - now.timeIntervalSince(lastFlushDate), 0.01)
                pendingFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self, !Task.isCancelled else { return }
                    self.pendingFlushTask = nil
                    if let pending = self.pendingFlush {
                        self.pendingFlush = nil
                        self.flush(pending)
                    }
                }
            }
        }
    }

    /// 真正落盘 + reload（fix222 面 C 从 publish 尾部
    /// 抽出，合并窗即时/窗尾共用）。写失败不消费
    /// 签名，下一次 publish 自动重试（原语义）。
    private func flush(_ pending: PendingFlush) {
        logGroupResolutionOnce()
        writeArtworkIfNeeded(fingerprint: pending.fingerprint,
                             data: pending.artworkData)
        let writtenTargets = writeStateToCandidates(pending.payloadData)
        guard writtenTargets > 0 else {
            logPublishFailure("无可写 App Group 候选（\(pending.trackName)）")
            return
        }
        lastSignature = pending.signature
        lastFlushedTrackKey = pending.trackKey
        lastFlushedIsPlaying = pending.isPlaying
        lastFlushedFingerprint = pending.fingerprint
        lastFlushedIsFavorite = pending.isFavorite
        lastFlushedRate = pending.rate
        lastFlushDate = Date()
        // fix221：心跳写不刷发布日志（每 10 秒一条无信息量，
        // 失败日志不受影响照常出）、不重载 timeline
        // （小组件按新鲜度截止 policy 自行重读）。
        if !pending.suppressReload {
            DiagnosticLogStore.shared.append(
                level: .info,
                category: "桌面小组件",
                message: "已发布状态：\(pending.trackName)（\(pending.payloadData.count) 字节，写入 \(writtenTargets) 个候选，group \(Self.groupID)）",
                runCategory: .playback)
            WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
        }
    }

    /// fix241-C ① 实际写入候选：探针已确认扩展
    /// 读取的候选时只写该候选（defaults+容器文件
    /// 双写保留）；未确认维持全候选冗余。
    private var writeCandidateIDs: [String] {
        if let confirmedGroupID {
            return [confirmedGroupID]
        }
        return Self.candidateGroupIDs
    }

    /// 状态写入候选（fix241-C ① 已确认时单候选）：
    /// defaults 与容器文件双写，任一成功即计一个
    /// 目标。fix201：去掉 synchronize() 阻塞刷盘
    /// （每候选一次、最多 5 次，是星星翻面延迟的
    /// 一环）——defaults 经 cfprefsd 跨进程传播、
    /// 容器文件原子写立即可见，扩展 loadState 双
    /// 通道按 updatedEpoch 取最新，去掉不影响可见性。
    private func writeStateToCandidates(_ data: Data) -> Int {
        var written = 0
        for id in writeCandidateIDs {
            // 容器不可用时该 suite 的 defaults 也不共享，不计成功。
            guard let container = Self.containerURL(for: id) else { continue }
            var targetWritten = false
            if let defaults = UserDefaults(suiteName: id) {
                defaults.set(data, forKey: Self.defaultsKey)
                targetWritten = true
            }
            let url = container.appendingPathComponent(Self.stateRelativePath)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            do {
                try data.write(to: url, options: .atomic)
                targetWritten = true
            } catch {
                // 容器写失败：靠 defaults 一路与下一次发布重试。
            }
            if targetWritten {
                written += 1
            }
        }
        // 已确认候选突然不可写（重签换组等）：撤销
        // 确认并全候选重试一次，不把瘦身变成断写。
        if written == 0, confirmedGroupID != nil {
            confirmedGroupID = nil
            return writeStateToCandidates(data)
        }
        return written
    }

    private func logPublishFailure(_ reason: String) {
        DiagnosticLogStore.shared.append(
            level: .warning,
            category: "桌面小组件",
            message: "状态发布失败：\(reason)，候选 \(Self.candidateGroupIDs.joined(separator: ","))",
            runCategory: .playback)
    }

    /// 扩展读取侧探针回读：探针内容变化时写入诊断日志，
    /// 使「扩展读到了什么」在 App 侧可核。
    private func logExtensionProbeIfChanged() {
        for id in writeCandidateIDs {
            guard let container = Self.containerURL(for: id) else { continue }
            let url = container.appendingPathComponent(Self.probeRelativePath)
            guard let probe = try? String(contentsOf: url, encoding: .utf8) else {
                continue
            }
            // fix241-C ①：读到探针即确认扩展读的是
            // 该候选，此后只写该候选。
            if confirmedGroupID == nil {
                confirmedGroupID = id
            }
            if probe != lastLoggedProbes[id] {
                lastLoggedProbes[id] = probe
                DiagnosticLogStore.shared.append(
                    level: .info,
                    category: "桌面小组件",
                    message: "扩展探针（\(id)）：\(probe)",
                    runCategory: .playback)
            }
        }
    }

    // MARK: - 共享区（与 NowPlayingWidgetStore 同口径）

    private static let widgetKind = "CyanicNowPlayingWidget"
    private static let defaultsKey = "widget.nowPlaying.v1"
    private static let artworkRelativePath = "NowPlayingWidget/artwork.jpg"
    private static let stateRelativePath = "NowPlayingWidget/state.json"
    private static let probeRelativePath = "NowPlayingWidget/probe.txt"
    private static let literalGroupID = "group.xiaxia.Auqarx.cyanic"

    /// 签名形态终局（fix191，与扩展侧同口径）：容器全不可用
    /// 时按 profile 证据分三类，处置各不相同（CodaTweak
    /// 签名矩阵：Zeus 型不开通共享组、LCSign「移除
    /// embedded」删描述文件、appex entitlement 不一致）。
    enum GroupTerminalState: Sendable {
        case ok
        case profileMissing
        case profileNoGroupEntitlement
        case profileGroupContainerNil

        var logName: String {
            switch self {
            case .ok: return "ok"
            case .profileMissing: return "profileMissing"
            case .profileNoGroupEntitlement: return "profileNoGroupEntitlement"
            case .profileGroupContainerNil: return "profileGroupContainerNil"
            }
        }

        var guidance: String {
            switch self {
            case .ok:
                return ""
            case .profileMissing:
                return "签名描述文件缺失（LCSign「移除 embedded」已删 embedded.mobileprovision），共享组权限不生效。请在 LCSign 关掉「移除 embedded」重新签名安装，或换 SideStore/AltStore 签名；重签后删掉残留小组件再重新添加。"
            case .profileNoGroupEntitlement:
                return "签名未开通共享组：描述文件无 application-groups（Zeus 型 ID 签不开通共享组；LCSign 若未注册组也落此终局）。请换 SideStore/AltStore 签名（会据包内预烘焙声明注册 App Group），或证书签名时不要导入任何 entitlements 文件。"
            case .profileGroupContainerNil:
                return "appex entitlement 不一致：描述文件声明了共享组但小组件扩展容器不可用。请确认小组件扩展一同签名、签名时不要导入 entitlements 文件；证书签名改 bundle ID 时小组件 ID 须同步改为主包名 + .widget。"
            }
        }
    }

    struct ProfileDiscovery: Sendable {
        var profilePresent: Bool
        var groups: [String]
        var teamID: String?
    }

    private nonisolated static let profileDiscovery: ProfileDiscovery = {
        HomeWidgetStatePublisher.discoverProfile()
    }()

    static var terminalState: GroupTerminalState {
        if candidateGroupIDs.contains(where: { containerURL(for: $0) != nil }) {
            return .ok
        }
        if !profileDiscovery.profilePresent {
            return .profileMissing
        }
        if profileDiscovery.groups.isEmpty {
            return .profileNoGroupEntitlement
        }
        return .profileGroupContainerNil
    }

    /// 设置页「小组件共享组」行数据源（fix191）：终局与处置
    /// 文案，ok 时只报选用 group。
    var widgetGroupStatusText: String {
        let state = Self.terminalState
        if state == .ok {
            return "共享组已开通（\(Self.groupID)），小组件可读取播放状态。"
        }
        return state.guidance
    }

    /// 候选 group id，与扩展侧 `NowPlayingWidgetStore` 同一算法
    /// （profile 真值 → ALTAppGroups 容错解析 → 团队 id 推导
    /// → bundle id 团队后缀 → 字面）。fix191：重签只改
    /// entitlement 时，真实 group id 只在 profile 里可发现。
    /// fix204c：nonisolated+internal 供 BatteryUsageStore 同口径读小组件电池计数。
    nonisolated static let candidateGroupIDs: [String] = {
        var result: [String] = []
        func append(_ id: String) {
            if id.hasPrefix("group."), !result.contains(id) {
                result.append(id)
            }
        }
        for id in HomeWidgetStatePublisher.profileDiscovery.groups {
            append(id)
        }
        for id in HomeWidgetStatePublisher.altAppGroups(in: Bundle.main.infoDictionary) {
            append(id)
        }
        // 扩展 plist 来源：个别重签工具只给 appex 写 ALTAppGroups。
        let appexPlist = Bundle.main.bundleURL
            .appendingPathComponent("PlugIns/EchoMusicWidget.appex/Info.plist")
        for id in HomeWidgetStatePublisher.altAppGroups(
            in: NSDictionary(contentsOf: appexPlist) as? [String: Any]) {
            append(id)
        }
        if let teamID = HomeWidgetStatePublisher.discoveredTeamID() {
            append(HomeWidgetStatePublisher.literalGroupID + "." + teamID)
            if let bundleID = Bundle.main.bundleIdentifier {
                append("group." + bundleID + "." + teamID)
            }
        }
        if let suffix = HomeWidgetStatePublisher.bundleTeamSuffix() {
            append(HomeWidgetStatePublisher.literalGroupID + "." + suffix)
        }
        append(HomeWidgetStatePublisher.literalGroupID)
        return result
    }()

    private nonisolated static func discoverProfile() -> ProfileDiscovery {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url),
              let parsed = parseProfile(data) else {
            return ProfileDiscovery(profilePresent: false, groups: [], teamID: nil)
        }
        return parsed
    }

    private nonisolated static func parseProfile(_ data: Data) -> ProfileDiscovery? {
        guard let xmlStart = data.range(of: Data("<?xml".utf8)),
              let plistEnd = data.range(of: Data("</plist>".utf8)) else {
            return nil
        }
        let xml = data.subdata(in: xmlStart.lowerBound..<plistEnd.upperBound)
        guard let object = try? PropertyListSerialization.propertyList(
            from: xml, options: [], format: nil),
              let root = object as? [String: Any] else {
            return nil
        }
        var groups: [String] = []
        if let entitlements = root["Entitlements"] as? [String: Any],
           let raw = entitlements["com.apple.security.application-groups"] {
            if let list = raw as? [String] {
                groups = list
            } else if let single = raw as? String {
                groups = [single]
            }
        }
        var teamID: String?
        if let teams = root["TeamIdentifier"] as? [String] {
            teamID = teams.first
        }
        if teamID == nil,
           let entitlements = root["Entitlements"] as? [String: Any],
           let appID = entitlements["application-identifier"] as? String,
           let dot = appID.firstIndex(of: ".") {
            teamID = String(appID[..<dot])
        }
        return ProfileDiscovery(profilePresent: true, groups: groups, teamID: teamID)
    }

    private nonisolated static func discoveredTeamID() -> String? {
        if let teamID = profileDiscovery.teamID, !teamID.isEmpty {
            return teamID
        }
        return keychainTeamID()
    }

    private nonisolated static func keychainTeamID() -> String? {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "cyanic.widget.teamprobe",
            kSecAttrService as String: "cyanic.widget",
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = Data([0x01])
        addQuery[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        let status = SecItemAdd(addQuery as CFDictionary, &item)
        defer { SecItemDelete(baseQuery as CFDictionary) }
        guard status == errSecSuccess,
              let attributes = item as? [String: Any],
              let accessGroup = attributes[kSecAttrAccessGroup as String] as? String,
              let dot = accessGroup.firstIndex(of: ".") else {
            return nil
        }
        let teamID = String(accessGroup[..<dot])
        return teamID.isEmpty ? nil : teamID
    }

    private static let groupID: String = {
        for id in HomeWidgetStatePublisher.candidateGroupIDs
        where HomeWidgetStatePublisher.containerURL(for: id) != nil {
            return id
        }
        return HomeWidgetStatePublisher.candidateGroupIDs.first
            ?? HomeWidgetStatePublisher.literalGroupID
    }()

    private nonisolated static func altAppGroups(in info: [String: Any]?) -> [String] {
        guard let raw = info?["ALTAppGroups"] else { return [] }
        if let list = raw as? [String] {
            return list
        }
        if let single = raw as? String {
            return [single]
        }
        if let mixed = raw as? [Any] {
            return mixed.compactMap { $0 as? String }
        }
        return []
    }

    private nonisolated static func bundleTeamSuffix() -> String? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let knownPrefixes = ["xiaxia.Auqarx.cyanic.widget", "xiaxia.Auqarx.cyanic"]
        for prefix in knownPrefixes where bundleID.hasPrefix(prefix + ".") {
            let suffix = String(bundleID.dropFirst(prefix.count + 1))
            let allowed = CharacterSet.alphanumerics
            if suffix.count >= 6,
               suffix.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
                return suffix
            }
        }
        return nil
    }

    private nonisolated static func containerURL(for id: String) -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
    }

    private func logGroupResolutionOnce() {
        guard !didLogGroupResolution else { return }
        didLogGroupResolution = true
        let probeStates = Self.candidateGroupIDs.map { id in
            "\(id)=\(Self.containerURL(for: id) == nil ? "nil" : "可用")"
        }.joined(separator: "，")
        let profile = Self.profileDiscovery
        let terminal = Self.terminalState
        let profileText = profile.profilePresent
            ? "profile 在，application-groups=\(profile.groups.isEmpty ? "无" : profile.groups.joined(separator: ","))，team=\(profile.teamID ?? "无")"
            : "profile 不存在（embedded.mobileprovision 缺失或不可解析）"
        var message = "App Group 解析：选用 \(Self.groupID)，候选容器 \(probeStates)；\(profileText)；终局 \(terminal.logName)"
        if terminal != .ok {
            message += "。处置：\(terminal.guidance)"
        }
        DiagnosticLogStore.shared.append(
            level: terminal == .ok ? .info : .warning,
            category: "桌面小组件",
            message: message,
            runCategory: .playback)
    }

    private func writeArtworkIfNeeded(fingerprint: String, data: Data?) {
        guard fingerprint != lastArtworkFingerprint else { return }
        var succeeded = false
        for id in writeCandidateIDs {
            guard let container = Self.containerURL(for: id) else { continue }
            let url = container.appendingPathComponent(Self.artworkRelativePath)
            if let data {
                try? FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                do {
                    try data.write(to: url, options: .atomic)
                    succeeded = true
                } catch {
                    // 单候选写失败：靠其他候选与下一次发布重试。
                }
            } else {
                // 新曲封面未到：删旧封面，小组件先显示占位，不串上一首的图。
                try? FileManager.default.removeItem(at: url)
                succeeded = true
            }
        }
        // 全部候选失败时不消费指纹，下一次发布重试。
        if succeeded {
            lastArtworkFingerprint = fingerprint
        }
    }

    /// fix249-C ⑤：封面指纹缓存入口。无封面时
    /// 指纹为 none-<trackKey> 本就廉价不入缓存；
    /// 有封面时 trackKey+count+地址全同才复用
    /// （缓存持有 Data，地址在持有期不被复用，
    /// 同址同长必同缓冲）。
    private func cachedArtworkFingerprint(
        trackKey: String, data: Data?
    ) -> String {
        guard let data, !data.isEmpty else {
            return Self.artworkFingerprint(
                trackKey: trackKey, data: data)
        }
        let address = data.withUnsafeBytes { buffer in
            buffer.baseAddress.map { Int(bitPattern: $0) } ?? 0
        }
        if let cache = artworkFingerprintCache,
           cache.trackKey == trackKey,
           cache.data.count == data.count,
           cache.address == address, address != 0 {
            return cache.fingerprint
        }
        let fingerprint = Self.artworkFingerprint(
            trackKey: trackKey, data: data)
        artworkFingerprintCache = (
            trackKey: trackKey, data: data,
            address: address, fingerprint: fingerprint)
        return fingerprint
    }

    private static func artworkFingerprint(trackKey: String, data: Data?) -> String {
        guard let data else { return "none-\(trackKey)" }
        // FNV-1a 64 位：跨启动稳定，仅作变化令牌。
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "\(trackKey)-\(data.count)-\(String(hash, radix: 16))"
    }
}

// MARK: - 小组件命令桥（供 App 目标的 AudioPlaybackIntent 与深链调用）

public enum HomeWidgetPlaybackBridge {
    public static func togglePlayPause() async {
        await PlayerService.shared.widgetTogglePlayPause()
    }

    public static func next() async {
        await PlayerService.shared.widgetNext()
    }

    public static func previous() async {
        await PlayerService.shared.widgetPrevious()
    }

    public static func toggleFavorite() async {
        await PlayerService.shared.widgetToggleFavorite()
    }

    /// 小组件本体点按深链：打开播放页；冷启动未加载的会话
    /// （上次那首、引擎无曲）顺带续播，暂停中的会话只开页不自动放。
    public static func openNowPlayingPage() {
        Task { @MainActor in
            await PlayerService.shared.openNowPlayingFromWidget()
        }
    }
}

extension PlayerService {
    /// 小组件播放/暂停：冷启动续播路径（引擎未加载）先等完整
    /// 队列恢复落定再起播，避免抢跑使队列永不合并、播完即停；
    /// 暖路径（引擎已加载）零延迟直达 toggle。
    func widgetTogglePlayPause() async {
        activateRuntimeIfNeeded()
        if !hasLoadedBackendItem {
            await waitForLaunchRestoreSettled()
        }
        togglePlayPause()
    }

    /// 小组件下一首：冷启动时完整队列恢复是异步解码，先有界
    /// 等待恢复落定再推进，避免在未合并队列上切歌。
    func widgetNext() async {
        await waitForLaunchRestoreSettled()
        next()
    }

    func widgetPrevious() async {
        await waitForLaunchRestoreSettled()
        previous()
    }

    /// 小组件星星（fix192）：切换当前曲目收藏（本地优先 +
    /// 异步官方同步，复用 TrackFavoriteAction），随后重发
    /// 状态使星星即时翻面。fix201：收藏只需当前曲目、
    /// 不等完整队列恢复落定（冷启动恢复解码可达数秒，
    /// 是星星不灵敏主因）；currentTrack 未就绪时只等
    /// 它出现（≤1.2s），就绪即翻。重发由
    /// TrackFavoriteAction.setLiked 内部完成（record 后
    /// republish），此处不重复调用。
    func widgetToggleFavorite() async {
        activateRuntimeIfNeeded()
        if currentTrack == nil {
            let deadline = Date().addingTimeInterval(1.2)
            while currentTrack == nil, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        guard let track = currentTrack else { return }
        TrackFavoriteAction.toggle(track)
    }

    func openNowPlayingFromWidget() async {
        activateRuntimeIfNeeded()
        guard currentTrack != nil else { return }
        // 播放页先开（点封面即达），冷启动续播等队列恢复
        // 落定后再起播，避免抢跑使完整队列永不合并。
        showNowPlaying = true
        if !isPlaying, !hasLoadedBackendItem {
            await waitForLaunchRestoreSettled()
            if !isPlaying, !hasLoadedBackendItem {
                _ = resumeLastPlayback()
            }
        }
    }

    private func waitForLaunchRestoreSettled() async {
        // 落定要求运行时激活与后台解码双真：等待前必须先同步
        // 激活（startRuntime 启动解码、activateRuntimeIfNeeded
        // 绕过首帧门控），否则后台拉起时等待必然超时。
        activateRuntimeIfNeeded()
        guard !launchRestoreSettled else { return }
        let deadline = Date().addingTimeInterval(3)
        while !launchRestoreSettled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if !launchRestoreSettled {
            DiagnosticLogStore.shared.append(
                level: .warning,
                category: "桌面小组件",
                message: "冷启动切歌等待队列恢复超时（3s），按当前快照执行",
                runCategory: .playback)
        }
    }
}
#endif

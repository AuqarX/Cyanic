import Foundation
import CryptoKit
import Compression

/// One QQ song a duration report can name: the catalogue
/// `songmid`, the numeric song id when the host already
/// knows it (resolved through song detail otherwise), and
/// the display facts the report and logs carry.
struct QQReportSong: Sendable {
    let songMid: String
    let numericID: Int?
    let title: String
    let artistNames: [String]
    let durationMS: Int
    /// QQ media mid (strMediaMid) when the track carries
    /// it: the vkey fetch filenames are built from it
    /// (plugin vkeyResult pref), and without it the
    /// CgiGetVkey answer comes back empty for tracks
    /// whose file name differs from the songmid.
    var mediaMid: String? = nil
}

/// One settled listening segment for the QQ reporter: real
/// audible seconds from the host segment accounting, the
/// vkey of the stream that actually played (nil when a
/// custom/cache stream served — the reporter then makes
/// one account-bound vkey fetch to bind the report), and
/// whether this is the session's first segment (the
/// recent-play write rides it).
struct QQReportSegment: Sendable {
    let song: QQReportSong
    let seconds: Int
    let interrupted: Bool
    let firstForSession: Bool
    let streamVKey: String?
    let servedOfficialQQ: Bool
    let isTrial: Bool
}

/// Official QQ account counts read by the host (fix170):
/// every field optional — a field the official read side
/// did not return stays nil and the card falls back per
/// field, never to an invented number.
struct QQOfficialCounts: Sendable {
    var level: Int?
    /// Official SoundPower title for the level (fix176):
    /// level 0 is the real S0 tier, so the title — not a
    /// `> 0` test — decides whether a level renders.
    var levelName: String?
    /// Official SoundPower badge icon URL from `powerInfo.icon`.
    var levelIconURL: String?
    var follows: Int?
    var fans: Int?
    /// QQ's official listening metric is duration, not a
    /// song count; the read side no longer fills this
    /// (fix173). Kept for the plugin-statistics fallback
    /// merge in the session store.
    var listenSongs: Int?
    var todaySeconds: Int?
    var totalDurationSeconds: Int?
    /// fix191：累计值是否为「今日下限兜底」（年报腿未取到
    /// 终身累计时累计被今日秒数托底）。UI 须明示口径，
    /// 不得把今日下限冒充终身累计。
    var totalIsTodayFloor = false
    var powerValue: Int?
    /// Weekly listening-rank summary (fix176): the top
    /// track of `ListenReportSvr.GetRank` (type 2) and
    /// its listen count, for the account-page row.
    var rankTopTitle: String?
    var rankTopCount: Int?
    /// Weekly listening-report summary (fix176):
    /// `ListenReportSvr.GetBar` (type 2) seconds and
    /// listen count for the current week.
    var reportWeekSeconds: Int?
    var reportWeekCount: Int?
    var nickname: String?
    var avatarURL: String?
    var backgroundURL: String?
    var encryptedID: String?

    var hasAnyField: Bool {
        level != nil || levelName != nil || follows != nil || fans != nil
            || listenSongs != nil || todaySeconds != nil
            || totalDurationSeconds != nil || powerValue != nil
            || rankTopTitle != nil || rankTopCount != nil
            || reportWeekSeconds != nil || reportWeekCount != nil
            || nickname != nil || avatarURL != nil
            || backgroundURL != nil
    }
}

/// Failure of a host-direct QQ musicu call (fix172):
/// carries the wire code when the server answered, so
/// callers can tell an expired session from a rejection.
struct QQHostMusicuError: Error, LocalizedError {
    var code: Int?
    let detail: String
    var errorDescription: String? { detail }
}

/// Host-built QQ listening-duration reporter (fix170),
/// the QQ counterpart of the built-in NCBL reporter. The
/// QQ plugin carries no playback reporting at all, so the
/// host reports settled segments itself over the official
/// Android statistics channel (`imusic_tj`), writes the
/// recent-play list back (`PlayRecentlyWrite`), and reads
/// the result back through SoundPower's today-duration
/// figure. Discipline mirrors the community precedent:
/// only real audible seconds, bound to a real vkey,
/// incremental ledger, a sent report is never resent
/// (the channel is not idempotent), and every failure
/// lands as a named log line without touching playback.
@MainActor
final class QQDurationReporter {
    static let shared = QQDurationReporter()

    private init() {}

    // MARK: - Segment reporting

    private enum SendOutcome {
        case accepted
        /// Failed before the report left the device
        /// (credentials / session / id resolution): the
        /// segment may safely wait in the pending queue.
        case preSendFailed(String)
        /// The server answered with a rejection code.
        case rejected(String)
        /// The request may have landed; never resent.
        case uncertain(String)
        case skipped(String)
    }

    private var pendingSegments: [QQReportSegment] = []
    private var pendingLoaded = false
    /// fix267: set when a forced renewal lands during
    /// the current segment; the segment tail then
    /// flushes the pending queue ignoring backoff, so
    /// segments queued while the session was dead
    /// report as soon as renewal succeeds instead of
    /// waiting out their retry window.
    private var renewalLandedInCurrentSegment = false

    /// Persisted pending segment (fix222 item 16).
    /// `attempted` marks a segment whose send may have
    /// reached the wire: the QQ channel is not
    /// idempotent, so an attempted segment found after
    /// a relaunch is dropped, never resent — the same
    /// discipline the in-memory queue kept, now across
    /// process death. Unattempted segments flush at
    /// the next opportunity.
    private struct PersistedSegment: Codable {
        var id: UUID = UUID()
        var songMid: String
        var numericID: Int?
        var title: String
        var artistNames: [String]
        var durationMS: Int
        var mediaMid: String?
        var seconds: Int
        var interrupted: Bool
        var firstForSession: Bool
        var streamVKey: String?
        var servedOfficialQQ: Bool
        var isTrial: Bool
        var attempted: Bool
        var queuedAt: Date
        /// Retry backoff state (fix223 B3, mirroring
        /// `PendingFavoriteSyncStore`); optional so
        /// queues persisted before backoff existed
        /// still decode.
        var attemptCount: Int?
        var nextAttemptAt: Date?

        init(segment: QQReportSegment, attempted: Bool, queuedAt: Date,
             attemptCount: Int? = nil, nextAttemptAt: Date? = nil) {
            songMid = segment.song.songMid
            numericID = segment.song.numericID
            title = segment.song.title
            artistNames = segment.song.artistNames
            durationMS = segment.song.durationMS
            mediaMid = segment.song.mediaMid
            seconds = segment.seconds
            interrupted = segment.interrupted
            firstForSession = segment.firstForSession
            streamVKey = segment.streamVKey
            servedOfficialQQ = segment.servedOfficialQQ
            isTrial = segment.isTrial
            self.attempted = attempted
            self.queuedAt = queuedAt
            self.attemptCount = attemptCount
            self.nextAttemptAt = nextAttemptAt
        }

        var segment: QQReportSegment {
            QQReportSegment(
                song: QQReportSong(
                    songMid: songMid, numericID: numericID,
                    title: title, artistNames: artistNames,
                    durationMS: durationMS, mediaMid: mediaMid),
                seconds: seconds, interrupted: interrupted,
                firstForSession: firstForSession,
                // A vkey older than an hour is dropped so
                // the reporter refetches an account-bound
                // one instead of binding a stale stream.
                streamVKey: Date().timeIntervalSince(queuedAt) > 3600
                    ? nil : streamVKey,
                servedOfficialQQ: servedOfficialQQ,
                isTrial: isTrial)
        }
    }

    private var persistedPending: [PersistedSegment] = []

    private static let pendingDefaultsKey = "qq.pendingReportSegments.v1"

    /// Pending-segment retry backoff (fix223 B3,
    /// mirroring `PendingFavoriteSyncStore`):
    /// 60 s × 2^n capped at 30 minutes, at most
    /// 3 due segments attempted per flush round.
    /// Backoff never drops accounting: a
    /// pre-send failure stays persisted and
    /// retries when due, and the attempted-marker
    /// discipline (never resend a report that may
    /// have landed) is unchanged.
    private static let retryBackoffBase: TimeInterval = 60
    private static let retryBackoffCap: TimeInterval = 30 * 60
    private static let flushRoundLimit = 3

    private func loadPendingIfNeeded() {
        guard !pendingLoaded else { return }
        pendingLoaded = true
        guard let data = UserDefaults.standard.data(
                forKey: Self.pendingDefaultsKey),
              let restored = try? JSONDecoder().decode(
                [PersistedSegment].self, from: data)
        else { return }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        persistedPending = restored.filter {
            !$0.attempted && $0.queuedAt >= cutoff
        }
        pendingSegments = persistedPending.map(\.segment)
        persistPending()
    }

    private func persistPending() {
        if let data = try? JSONEncoder().encode(persistedPending) {
            UserDefaults.standard.set(data, forKey: Self.pendingDefaultsKey)
        }
    }

    /// Background-tail flush (fix222 item 16): attempts
    /// each queued segment once inside the budget;
    /// pre-send failures stay queued for the next
    /// playback period or wake.
    func flushPendingForTail(deadline: Date?) async {
        loadPendingIfNeeded()
        guard !pendingSegments.isEmpty else { return }
        let previous = reportChain
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.flushPendingSegments(deadline: deadline)
        }
        reportChain = task
        await task.value
    }
    private var vkeyCache: [String: (vkey: String, fetchedAt: Date)] = [:]
    private var vkeyFailureCooldownUntil: [String: Date] = [:]

    private var reportChain: Task<Void, Never>?

    /// Reports one settled segment. Pre-send failures join
    /// the pending queue (flushed once at the next
    /// segment); a report that reached the wire is never
    /// resent, whatever the outcome. Segments run
    /// serially through a chain (fix170 复核 S5):
    /// MainActor reentrancy across awaits must not let
    /// two segments interleave allowance checks or race
    /// the first GetSession of the day.
    func reportSegment(_ segment: QQReportSegment) async {
        let previous = reportChain
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.performReportSegment(segment)
        }
        reportChain = task
        await task.value
    }

    private func performReportSegment(_ segment: QQReportSegment) async {
        loadPendingIfNeeded()
        renewalLandedInCurrentSegment = false
        await flushPendingSegments(deadline: nil)
        // fix222 item 16: persist as attempted before
        // the send, so a crash mid-send drops the
        // segment on relaunch instead of resending a
        // report that may have landed.
        let marker = PersistedSegment(
            segment: segment, attempted: true, queuedAt: Date())
        persistedPending.append(marker)
        persistPending()
        let outcome = await sendSegment(segment)
        persistedPending.removeAll { $0.id == marker.id }
        if case .preSendFailed(let reason) = outcome {
            queuePending(segment, attemptCount: 1)
            log(.info, "QQ 上报待补",
                "歌曲《\(segment.song.title)》\(segment.seconds) 秒待补报：\(reason)（第 1 次失败，60 秒后重试）")
        } else {
            persistPending()
        }
        // fix267: renewal landed mid-segment — queued
        // unattempted segments (never sent, so the
        // non-idempotent channel is safe) flush now,
        // ignoring backoff. Attempted markers are
        // still never resent.
        if renewalLandedInCurrentSegment {
            renewalLandedInCurrentSegment = false
            await flushPendingSegments(
                deadline: nil, ignoreBackoff: true)
        }
    }

    /// Attempts due pending segments (fix223 B3):
    /// segments inside their backoff window are
    /// skipped untouched, and one round attempts
    /// at most `flushRoundLimit` segments. The
    /// old shape drained and re-sent the whole
    /// queue on every segment, so a pre-send
    /// failure day re-ran session/identity/vkey
    /// prelude requests for every queued segment
    /// per track. Attempted-marker discipline is
    /// unchanged: the marker persists before the
    /// send, and only a pre-send failure requeues
    /// (with the next backoff step).
    private func flushPendingSegments(
        deadline: Date?, ignoreBackoff: Bool = false
    ) async {
        loadPendingIfNeeded()
        let now = Date()
        let due = persistedPending.filter {
            !$0.attempted
                && (ignoreBackoff
                    || ($0.nextAttemptAt ?? .distantPast) <= now)
        }
        let round = Array(due.prefix(Self.flushRoundLimit))
        let backoffSkipped = persistedPending.filter { !$0.attempted }.count - due.count
        let roundSkipped = due.count - round.count
        if backoffSkipped > 0 || roundSkipped > 0 {
            log(.info, "QQ 待补报退避跳过",
                "本轮尝试 \(round.count) 段，退避中跳过 \(backoffSkipped) 段，超单轮上限顺延 \(roundSkipped) 段")
        }
        for entry in round {
            if let deadline, Date() >= deadline { break }
            guard let index = persistedPending.firstIndex(
                where: { $0.id == entry.id }) else { continue }
            let segment = persistedPending[index].segment
            let attempts = (persistedPending[index].attemptCount ?? 0) + 1
            persistedPending[index].attempted = true
            persistPending()
            let outcome = await sendSegment(segment)
            persistedPending.removeAll { $0.id == entry.id }
            if case .preSendFailed = outcome {
                queuePending(segment, attemptCount: attempts)
            } else {
                persistPending()
            }
        }
        pendingSegments = persistedPending
            .filter { !$0.attempted }
            .map(\.segment)
    }

    private func queuePending(_ segment: QQReportSegment, attemptCount: Int) {
        let delay = min(
            Self.retryBackoffBase * pow(2, Double(max(0, attemptCount - 1))),
            Self.retryBackoffCap)
        pendingSegments.append(segment)
        persistedPending.append(PersistedSegment(
            segment: segment, attempted: false, queuedAt: Date(),
            attemptCount: attemptCount,
            nextAttemptAt: Date().addingTimeInterval(delay)))
        // fix222 item 16: the cap bounds storage, not
        // accounting — 100 segments with a 7-day
        // expiry instead of silently dropping at 20.
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        persistedPending.removeAll { $0.queuedAt < cutoff }
        if persistedPending.count > 100 {
            persistedPending.removeFirst(persistedPending.count - 100)
        }
        pendingSegments = persistedPending
            .filter { !$0.attempted }
            .map(\.segment)
        persistPending()
    }

    private func sendSegment(_ segment: QQReportSegment) async -> SendOutcome {
        guard segment.seconds > 0 else { return .skipped("零秒段") }
        if segment.isTrial {
            log(.info, "QQ 上报跳过",
                "歌曲《\(segment.song.title)》为试听流，不上报时长")
            return .skipped("试听流")
        }
        let allowance = Self.dailyLimitSeconds - dailyReportedSeconds()
        guard allowance > 0 else {
            log(.warning, "QQ 上报跳过",
                "今日上报已达 24 小时上限，跳过《\(segment.song.title)》\(segment.seconds) 秒")
            return .skipped("每日上限")
        }
        let seconds = min(segment.seconds, allowance, Self.dailyLimitSeconds)

        guard var cred = await credentials() else {
            return .preSendFailed("QQ 凭证不可用")
        }
        // Device identity first (fix173): GetSession and
        // the report comm must carry the bootstrapped
        // QIMEI; without it the statistics gateway sees
        // an unregistered device profile.
        await ensureDeviceBootstrap()
        // fix266 pre-send session probe: one fresh
        // today-seconds read (it doubles as the
        // readback baseline, replacing the cached
        // baseline fetch — one request per segment).
        // An expired session that forced renewal
        // cannot heal queues the segment instead of
        // sending a report the server accepts with
        // code=0 and never credits (2026-12-24 21:01
        // onward). Other unreadable answers proceed
        // as before: a broken read leg must not mute
        // reporting.
        let probe = await readTodaySecondsDetailed(cred: cred)
        if probe.expiredUnrecovered {
            log(.warning, "QQ 上报待补",
                "歌曲《\(segment.song.title)》\(seconds) 秒：会话过期且自动刷新失败，入待补报队列不照发")
            return .preSendFailed("QQ 会话过期且自动刷新失败")
        }
        let probeBaselineToday = probe.value
        // The probe may have forced a renewal; re-read
        // so session / identity / vkey / report all
        // carry the fresh credential, not the rejected
        // one the probe started with.
        if let fresh = await credentials() { cred = fresh }
        let session: (uid: String, sid: String)
        do {
            session = try await ensureSession(cred: cred)
            log(.info, "QQ 上报会话已建立",
                "uid=\(session.uid.isEmpty ? "无" : "已获取") sid=\(session.sid.isEmpty ? "无" : "已获取")")
        } catch {
            log(.warning, "QQ 上报会话失败", "统计会话获取失败（\(describe(error))）")
            return .preSendFailed("统计会话获取失败（\(describe(error))）")
        }
        let identity: (songMid: String, numericID: Int, mediaMid: String?)
        do {
            identity = try await resolveIdentity(song: segment.song, cred: cred)
        } catch {
            return .preSendFailed("歌曲编号解析失败（\(describe(error))）")
        }
        let vkey: String
        let vkeySource: String
        if let streamVKey = segment.streamVKey, !streamVKey.isEmpty {
            vkey = streamVKey
            vkeySource = "实际播放流"
            // 实际流 vkey 不入缓存（fix170 复核 S6）：
            // 流 vkey 过期后复用会绑失效 vkey 被拒且
            // 不重发；补取 vkey 才走缓存。
        } else if let fetched = await fetchVKey(
            songMid: identity.songMid, mediaMid: identity.mediaMid, cred: cred) {
            vkey = fetched
            vkeySource = "补取"
        } else {
            log(.info, "QQ 上报跳过",
                "歌曲《\(segment.song.title)》无真实 vkey（补取失败，具名原因见「QQ vkey 补取失败」行），不上报")
            return .skipped("无真实 vkey")
        }

        let baselineToday = probeBaselineToday
        let outcome = await sendDurationReport(
            cred: cred, session: session, songMid: identity.songMid,
            numericID: identity.numericID, seconds: seconds,
            durationMS: segment.song.durationMS,
            artistNames: segment.song.artistNames, vkey: vkey)
        switch outcome {
        case .accepted:
            addDailyReportedSeconds(seconds)
            log(.info, "QQ 上报已接收",
                "歌曲《\(segment.song.title)》songId=\(identity.numericID) 上报 \(seconds) 秒，vkey 来源=\(vkeySource)")
            if segment.firstForSession {
                await writeRecentPlay(cred: cred, songMid: identity.songMid,
                                      numericID: identity.numericID,
                                      title: segment.song.title)
            }
            confirmReadback(cred: cred, baselineToday: baselineToday,
                            reportedSeconds: seconds, title: segment.song.title)
            return .accepted
        case .rejected(let detail):
            log(.warning, "QQ 上报被拒",
                "歌曲《\(segment.song.title)》\(seconds) 秒：\(detail)")
            return .rejected(detail)
        case .uncertain(let detail):
            log(.warning, "QQ 上报结果不明",
                "歌曲《\(segment.song.title)》\(seconds) 秒：\(detail)（不重发，防重复累加）")
            return .uncertain(detail)
        case .preSendFailed(let reason):
            return .preSendFailed(reason)
        case .skipped(let reason):
            return .skipped(reason)
        }
    }

    // MARK: - imusic_tj wire

    private func sendDurationReport(
        cred: QQCredentials, session: (uid: String, sid: String),
        songMid: String, numericID: Int, seconds: Int,
        durationMS: Int, artistNames: [String], vkey: String
    ) async -> SendOutcome {
        let optime = Int(Date().timeIntervalSince1970)
        let timekey = Self.timekey(optime: optime, seconds: seconds, musicID: cred.musicID)
        let scene = Self.scenePayload(seconds: seconds)
        var comm: [(String, String)] = deviceFields()
        comm += [
            ("guid", deviceGUID()),
            ("qq", cred.musicID),
            ("authst", cred.authst),
            ("tmeLoginType", String(cred.loginType)),
            ("uid", session.uid),
            ("sid", session.sid),
        ]
        // Item attributes mirror the community-verified
        // Android client shape (fix173 audit against
        // L-1124/QQMusicApi): the gateway validates the
        // playback-context fields (songtype / paytype /
        // filetype / playmode …), and the earlier thin
        // attribute set (songtype=0, paytype=0,
        // filetype=0, no XML declaration) is the most
        // likely silent-rejection cause.
        let itemAttributes: [(String, String)] = [
            ("cmd", "1"),
            ("optime", String(optime)),
            ("nettype", "1030"),
            ("QQ", cred.musicID),
            ("uid", session.uid),
            ("os", "10"),
            ("model", "MI 6"),
            ("version", "14.9.0.8"),
            ("songtype", "1"),
            ("playtype", "5"),
            ("from", "8,"),
            ("openstore", "0"),
            ("crytype", "2"),
            ("paytype", "1"),
            ("hijackflag", "1001"),
            ("desktoplyric", "0"),
            ("playdevice", "0"),
            ("playlist_mode", "0"),
            ("outdev", "0"),
            ("url", "16"),
            ("playmode", "1"),
            ("repeat_times", "-1"),
            ("string25", "free"),
            ("string26", "n"),
            ("string29", "0"),
            ("supersound", "5"),
            ("cdn", ""),
            ("cdnip", ""),
            ("hasFirstBuffer", "3"),
            ("filetype", "4"),
            ("err", "0"),
            ("time2", "161"),
            ("issoftdecode", "1"),
            ("component_type", "-1"),
            ("wait_time", "325"),
            ("player_retry", "0"),
            ("audiotime", String(max(0, durationMS))),
            ("timekey", timekey),
            ("co_singer", artistNames.joined(separator: ",")),
            ("vkey", vkey),
            ("time", String(seconds)),
            ("play_duration_mi", String(seconds * 1_000)),
            ("errcode", ""),
            ("play_speed", "1.0"),
            ("vip_level", "69632"),
            ("audio_effect", "0:0"),
            ("string27", scene),
            ("songid", String(numericID)),
            ("singerid", "0"),
            ("fversion", "0"),
            ("buildver", "1"),
        ]
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\r\n<root>\r\n"
        for (key, value) in comm {
            xml += "    <\(key)>\(Self.xmlEscaped(value))</\(key)>\r\n"
        }
        xml += "    <cid>228</cid>\r\n    <item"
        for (key, value) in itemAttributes {
            xml += " \(key)=\"\(Self.xmlEscaped(value))\""
        }
        xml += "/>\r\n</root>"
        log(.info, "QQ 上报发送",
            "songId=\(numericID) 秒数=\(seconds) optime=\(optime) XML字节=\(xml.utf8.count)")

        guard let url = URL(string: "https://stat6.y.qq.com/android/fcgi-bin/imusic_tj") else {
            return .preSendFailed("上报地址不可用")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = Self.gzipStored(Data(xml.utf8))
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        request.setValue(Self.androidUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cred.cookieHeader, forHTTPHeaderField: "Cookie")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // fix222 面 C：QQ 时长上报分桶（reporting；
            // 改前宿主直连路径无网络计数）。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .reporting, bytesIn: 0,
                bytesOut: Int64(request.httpBody?.count ?? 0),
                failed: !Task.isCancelled)
            if Task.isCancelled { return .uncertain("请求被取消") }
            return .uncertain("网络请求失败")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        BatteryUsageStore.shared.recordNetwork(
            bucket: .reporting, bytesIn: Int64(data.count),
            bytesOut: Int64(request.httpBody?.count ?? 0),
            failed: status != 200)
        log(.info, "QQ 上报响应", "HTTP \(status) 回执字节=\(data.count)")
        guard status == 200 else {
            return status >= 500
                ? .uncertain("HTTP \(status)")
                : .rejected("HTTP \(status)")
        }
        guard let code = Self.parseReportCode(data) else {
            log(.warning, "QQ 上报响应不可判读",
                "回执前16字节=\(data.prefix(16).map { String(format: "%02x", $0) }.joined())")
            return .uncertain("回执不可判读")
        }
        log(.info, "QQ 上报响应码", "code=\(code)")
        return code == 0 ? .accepted : .rejected("服务端 code=\(code)")
    }

    private static func timekey(optime: Int, seconds: Int, musicID: String) -> String {
        let digest = Insecure.MD5.hash(
            data: Data("\(optime)\(seconds)\(musicID)gk2$Lh-&l4#!4iow".utf8))
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    private static func scenePayload(seconds: Int) -> String {
        // Community-verified scene shape: foreground
        // playback with the play-page share at 40% and
        // the tag fields the Android client sends.
        let object: [String: Int] = [
            "screen_on": 1, "app_in": 1,
            "app_time": seconds,
            "playpage_time": Int(Double(seconds) * 0.4),
            "tag_id": 10001, "tag_type": 15,
            "start_playtype": 0, "start_playtime": 0,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return data.base64EncodedString()
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// The `imusic_tj` receipt is JSON, sometimes behind a
    /// five-byte zero prefix and zlib wrapping. Try the
    /// plain, prefix-stripped and inflated forms.
    private static func parseReportCode(_ data: Data) -> Int? {
        var candidates: [Data] = [data]
        let stripped = Data(data.drop(while: { $0 == 0 }))
        if stripped != data { candidates.append(stripped) }
        if let brace = stripped.firstIndex(of: UInt8(ascii: "{")) {
            candidates.append(Data(stripped[brace...]))
        }
        for candidate in candidates {
            if let code = jsonCode(candidate) { return code }
        }
        for candidate in [stripped, Data(stripped.dropFirst(2))] {
            if let inflated = inflate(candidate), let code = jsonCode(inflated) {
                return code
            }
        }
        return nil
    }

    private static func jsonCode(_ data: Data) -> Int? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return intValue(root["code"])
    }

    private static func inflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var capacity = max(65_536, data.count * 4)
        for _ in 0..<4 {
            var destination = Data(count: capacity)
            let written = destination.withUnsafeMutableBytes { dst -> Int in
                data.withUnsafeBytes { src -> Int in
                    compression_decode_buffer(
                        dst.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity,
                        src.baseAddress!.assumingMemoryBound(to: UInt8.self), data.count,
                        nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0 {
                destination.count = written
                return destination
            }
            capacity *= 4
        }
        return nil
    }

    /// gzip framing around stored (uncompressed) DEFLATE
    /// blocks: the report XML is a few kilobytes, so the
    /// stored form is valid gzip the statistics gateway
    /// inflates identically, without a compression
    /// dependency.
    private static func gzipStored(_ data: Data) -> Data {
        var out = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        var offset = 0
        while offset < data.count || (data.isEmpty && offset == 0) {
            let chunk = data[offset..<min(offset + 65_535, data.count)]
            let isFinal = offset + chunk.count >= data.count
            out.append(isFinal ? 0x01 : 0x00)
            let length = UInt16(chunk.count)
            out.append(UInt8(length & 0xff))
            out.append(UInt8(length >> 8))
            let complement = ~length
            out.append(UInt8(complement & 0xff))
            out.append(UInt8(complement >> 8))
            out.append(chunk)
            offset += chunk.count
            if data.isEmpty { break }
        }
        let crc = crc32(data)
        out.append(UInt8(crc & 0xff))
        out.append(UInt8((crc >> 8) & 0xff))
        out.append(UInt8((crc >> 16) & 0xff))
        out.append(UInt8((crc >> 24) & 0xff))
        let size = UInt32(truncatingIfNeeded: data.count)
        out.append(UInt8(size & 0xff))
        out.append(UInt8((size >> 8) & 0xff))
        out.append(UInt8((size >> 16) & 0xff))
        out.append(UInt8((size >> 24) & 0xff))
        return out
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var table: [UInt32] = []
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) != 0 ? (0xedb88320 ^ (value >> 1)) : (value >> 1)
            }
            table.append(value)
        }
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
        }
        return crc ^ 0xffff_ffff
    }

    // MARK: - Recent-play write and readback

    private func writeRecentPlay(
        cred: QQCredentials, songMid: String, numericID: Int, title: String
    ) async {
        do {
            let data = try await musicuRefreshing(
                module: "music.musicasset.PlayRecentlyWrite",
                method: "ReportPlayRecentlyInfo",
                param: ["data": [[
                    "id": String(numericID), "type": 2,
                    "lastTime": Int(Date().timeIntervalSince1970),
                    "listenCnt": 1, "auxillaryID": songMid,
                ]]],
                cred: cred)
            let ret = Self.intValue(data["ret"]) ?? Self.intValue(data["retCode"])
            if ret == 0 || ret == nil {
                log(.info, "QQ 最近播放已回写", "歌曲《\(title)》已写入官方最近播放")
                await confirmRecentPlay(cred: cred, songMid: songMid,
                                        numericID: numericID, title: title)
            } else {
                log(.warning, "QQ 最近播放回写被拒",
                    "歌曲《\(title)》ret=\(ret ?? -1)")
            }
        } catch {
            log(.warning, "QQ 最近播放回写失败",
                "歌曲《\(title)》：\(describe(error))")
        }
    }

    private func confirmRecentPlay(
        cred: QQCredentials, songMid: String, numericID: Int, title: String
    ) async {
        guard let data = try? await musicuRefreshing(
            module: "music.musicasset.PlayRecentlyRead",
            method: "GetPlayRecentlyInfo",
            param: ["type": 2], cred: cred) else { return }
        var strings: [String] = []
        Self.collectStrings(data, into: &strings)
        if strings.contains(songMid) || strings.contains(String(numericID)) {
            log(.info, "QQ 最近播放已确认", "歌曲《\(title)》已出现在官方最近播放")
        }
    }

    private func confirmReadback(
        cred: QQCredentials, baselineToday: Int?,
        reportedSeconds: Int, title: String
    ) {
        Task { [weak self] in
            guard let self else { return }
            // fix223 B4: two rounds at +5 s / +40 s
            // checkpoints (sleeps 5 + 35), aligned
            // with the NCBL readback.
            var sawUnreadable = false
            var lastToday: Int?
            for delay in [5, 35] {
                try? await Task.sleep(for: .seconds(delay))
                let today = await self.readTodaySeconds(cred: cred)
                if today == nil { sawUnreadable = true }
                lastToday = today ?? lastToday
                guard let baselineToday else {
                    if let today {
                        self.log(.info, "QQ 上报已接收，回读未确认",
                            "歌曲《\(title)》上报 \(reportedSeconds) 秒；无上报前基线，今日有效时长现 \(today) 秒，待官方 App 对数")
                    } else {
                        self.log(.warning, "QQ 上报已接收，回读读不到",
                            "歌曲《\(title)》上报 \(reportedSeconds) 秒；无上报前基线且回读无数据（会话过期或网络），入账与否未知")
                    }
                    return
                }
                if let today, today > baselineToday {
                    self.log(.info, "QQ 上报已入账确认",
                        "歌曲《\(title)》上报 \(reportedSeconds) 秒；今日有效时长 \(baselineToday) → \(today) 秒（+\(today - baselineToday)）")
                    return
                }
            }
            if lastToday == nil || sawUnreadable && lastToday == baselineToday {
                self.log(.warning, "QQ 上报已接收，回读读不到",
                    "歌曲《\(title)》上报 \(reportedSeconds) 秒；回读无数据（会话过期或网络），入账与否未知，待官方 App 对数")
            } else {
                self.log(.info, "QQ 上报已接收，回读未确认",
                    "歌曲《\(title)》上报 \(reportedSeconds) 秒；今日有效时长读到 \(lastToday ?? -1) 秒未见增量，待官方 App 对数")
            }
        }
    }

    // MARK: - Official read side

    /// Host-direct musicu call for catalogue surfaces
    /// (fix172 Star Mix): reuses this reporter's Android
    /// device profile and credential parsing so the host
    /// speaks with one device identity. An expired-session
    /// code refreshes the cookie once (the session store's
    /// freshCookie already rides the plugin refresh chain)
    /// and retries a single time.
    func hostMusicuData(
        module: String, method: String, param: [String: Any]
    ) async throws -> [String: Any] {
        guard let cred = await credentials() else {
            throw QQHostMusicuError(code: nil, detail: "QQ 登录凭证不可用")
        }
        do {
            return try await musicu(module: module, method: method, param: param, cred: cred)
        } catch let error as QQReportError {
            guard let code = error.code,
                  Self.expiredSessionCodes.contains(code),
                  let refreshed = await credentials(forceRefresh: true) else {
                throw QQHostMusicuError(code: error.code, detail: error.detail)
            }
            do {
                return try await musicu(
                    module: module, method: method, param: param, cred: refreshed)
            } catch let retryError as QQReportError {
                throw QQHostMusicuError(code: retryError.code, detail: retryError.detail)
            }
        }
    }

    /// One sub-request of a batched musicu POST (fix265
    /// 在听热度榜： candidate-pool chart details and
    /// per-song listening counts ride one POST as
    /// req_0...req_N instead of N round trips).
    struct HostMusicuRequest {
        let module: String
        let method: String
        let param: [String: Any]
    }

    /// Batched host-direct musicu call: one POST carrying
    /// every request as req_0...req_N, results aligned
    /// with `requests`. A sub-request the server rejects
    /// (non-zero code/subcode, missing data) yields nil
    /// for that slot only — batch callers rank what
    /// answered and report the rest as failed instead of
    /// losing the whole batch. Transport failure and a
    /// missing credential throw, and an expired session
    /// refreshes once and retries, mirroring
    /// `hostMusicuData`.
    func hostMusicuBatch(
        _ requests: [HostMusicuRequest]
    ) async throws -> [[String: Any]?] {
        guard !requests.isEmpty else { return [] }
        guard let cred = await credentials() else {
            throw QQHostMusicuError(code: nil, detail: "QQ 登录凭证不可用")
        }
        let first = try await musicuBatch(requests, cred: cred)
        let sessionExpired = first.codes.contains {
            $0.map(Self.expiredSessionCodes.contains) ?? false
        }
        guard sessionExpired, first.results.allSatisfy({ $0 == nil }),
              let refreshed = await credentials(forceRefresh: true)
        else { return first.results }
        return try await musicuBatch(requests, cred: refreshed).results
    }

    private func musicuBatch(
        _ requests: [HostMusicuRequest], cred: QQCredentials
    ) async throws -> (results: [[String: Any]?], codes: [Int?]) {
        var comm = deviceComm()
        comm["qq"] = cred.musicID
        comm["authst"] = cred.authst
        comm["tmeLoginType"] = cred.loginType
        var payload: [String: Any] = ["comm": comm]
        for (index, request) in requests.enumerated() {
            payload["req_\(index)"] = [
                "module": request.module,
                "method": request.method,
                "param": request.param,
            ]
        }
        let root: [String: Any]
        do {
            root = try await postMusicu(payload: payload, cred: cred)
        } catch let error as QQReportError {
            throw QQHostMusicuError(code: error.code, detail: error.detail)
        }
        if let code = Self.intValue(root["code"]), code != 0 {
            throw QQHostMusicuError(code: code, detail: "批量请求顶层 code=\(code)")
        }
        var results: [[String: Any]?] = []
        var codes: [Int?] = []
        for index in requests.indices {
            guard let block = root["req_\(index)"] as? [String: Any] else {
                results.append(nil)
                codes.append(nil)
                continue
            }
            let code = Self.intValue(block["code"])
            let subcode = Self.intValue(block["subcode"])
            codes.append(code)
            if (code ?? 0) != 0 || (subcode ?? 0) != 0 {
                results.append(nil)
            } else {
                results.append(block["data"] as? [String: Any])
            }
        }
        return (results, codes)
    }

    /// Session-expired wire codes (plugin EXPIRED_CODES).
    private static let expiredSessionCodes: Set<Int> = [1000, 4000, 104400, 104401]

    // MARK: - Read-side circuit breaker + single flight (fix241)

    /// Known must-fail read endpoints (2026-12-22 log:
    /// GetBar 123 failures, QueryHugevipLevelRule 47,
    /// re-asked every round with no negative cache).
    /// A breaker opens after consecutive wire-code
    /// rejections — the server answered and refused —
    /// and stops asking for the cooldown; the first
    /// ask after the cooldown is a half-open probe, a
    /// success closes the breaker and clears the
    /// count, another wire rejection reopens it.
    /// Transport failures (no wire code: offline,
    /// timeout) never trip it, so a network outage
    /// does not mute the endpoint after reconnect.
    /// Playback-purpose resolution never passes
    /// through here, so the playback floor is
    /// untouched. Keys distinguish GetBar legs: the
    /// week leg (type 2) breaks per call, the year
    /// leg (type 4) breaks per whole shape ladder —
    /// breaking mid-ladder would starve the later
    /// shapes that exist to find a winning form.
    private var readEndpointBreakers:
        [String: (failures: Int, openUntil: Date)] = [:]
    private static let readBreakerCooldown: TimeInterval = 30 * 60

    private func readBreakerRemaining(key: String) -> TimeInterval? {
        guard let breaker = readEndpointBreakers[key] else { return nil }
        let remaining = breaker.openUntil.timeIntervalSinceNow
        return remaining > 0 ? remaining : nil
    }

    private func recordReadBreakerSuccess(key: String) {
        readEndpointBreakers[key] = nil
    }

    private func recordReadBreakerWireFailure(key: String, threshold: Int) {
        var breaker = readEndpointBreakers[key]
            ?? (failures: 0, openUntil: .distantPast)
        breaker.failures += 1
        if breaker.failures >= threshold {
            breaker.openUntil = Date().addingTimeInterval(
                Self.readBreakerCooldown)
            logRead("\(key) 熔断打开",
                    "连续 \(breaker.failures) 次服务端拒绝，停问 \(Int(Self.readBreakerCooldown / 60)) 分钟后半开重试")
        }
        readEndpointBreakers[key] = breaker
    }

    /// Whole-round single flight (fix241): concurrent
    /// profile refreshes used to each run the full
    /// ~17-endpoint round (44 rounds in 40 active
    /// minutes, same-second duplicates in the log).
    /// Concurrent callers now join the one in-flight
    /// round, and a caller arriving within 3 s of a
    /// finished round reuses its result instead of
    /// starting another.
    private var officialCountsTask: Task<QQOfficialCounts?, Never>?
    private var officialCountsLast:
        (finishedAt: Date, counts: QQOfficialCounts?)?

    func readOfficialCounts() async -> QQOfficialCounts? {
        if let officialCountsTask {
            logRead("官方读侧合并", "并入在飞整轮，不重复打端点")
            return await officialCountsTask.value
        }
        if let last = officialCountsLast,
           Date().timeIntervalSince(last.finishedAt) < 3 {
            logRead("官方读侧合并", "复用 3 秒内刚完成的整轮结果")
            return last.counts
        }
        // fix241 热降载扩面：fair 档起自动整轮暂停，
        // 有旧结果时复用旧值（账号卡不空白）；从未
        // 成功过仍跑一轮保首屏数据。
        if PowerConstraintPolicy.tierNow
            .pausesAutomaticNetworkRounds,
           let last = officialCountsLast,
           last.counts != nil {
            logRead("官方读侧合并", "热降载暂停自动整轮，复用上轮结果")
            return last.counts
        }
        let task = Task { await self.performReadOfficialCounts() }
        officialCountsTask = task
        let counts = await task.value
        officialCountsTask = nil
        officialCountsLast = (finishedAt: Date(), counts: counts)
        return counts
    }

    /// Host official read for the account card (fix173):
    /// homepage-header counts, SoundPower today/total
    /// duration and level, with relation-list totals as
    /// the fallback when the header omits a count. The
    /// transport bootstraps the Android device identity
    /// first (QIMEI + GetSession, the same bootstrap the
    /// QQ plugin runs before its collection RPCs) —
    /// without it the official endpoints answer with
    /// device-rejection codes and every field stays nil.
    /// Every call lands a diagnostic line (interface /
    /// wire code / fields hit / response key names, never
    /// credential values) so a device log can name the
    /// exact failing leg.
    private func performReadOfficialCounts() async -> QQOfficialCounts? {
        guard let cred = await credentials() else {
            logRead("官方读侧跳过", "无可用 QQ 登录凭证")
            return nil
        }
        await ensureDeviceBootstrap()
        var counts = QQOfficialCounts()
        counts.encryptedID = cred.encryptedID.isEmpty ? nil : cred.encryptedID
        // Header target order mirrors the plugin profile
        // read (fix173): encrypted uin first, numeric id
        // as the fallback when the encrypted target
        // answers without counts or profile. The log
        // names only the target kind, never the value.
        var headerTargets: [(uin: String, kind: String)] = []
        if !cred.encryptedID.isEmpty {
            headerTargets.append((cred.encryptedID, "加密uin"))
        }
        headerTargets.append((cred.musicID, "数字uin"))
        var header: [String: Any]?
        for target in headerTargets {
            header = await readCall(
                module: "music.UnifiedHomepage.UnifiedHomepageSrv",
                method: "GetHomepageHeader",
                param: ["uin": target.uin, "IsQueryTabDetail": 1],
                cred: cred)
            guard let fetchedHeader = header else { continue }
            let info = (fetchedHeader["Info"] as? [String: Any]) ?? fetchedHeader
            let hasCounts = Self.intValue(info["FollowNum"]) != nil
                || Self.intValue(info["FansNum"]) != nil
            let hasProfile = (info["BaseInfo"] as? [String: Any]) != nil
            if hasCounts || hasProfile {
                logRead("GetHomepageHeader 命中目标", "目标=\(target.kind)")
                break
            }
            logRead("GetHomepageHeader 空响应换目标", "目标=\(target.kind) Info键=\(Self.keyNames(info))")
            header = nil
        }
        if let header {
            let info = (header["Info"] as? [String: Any]) ?? header
            counts.follows = Self.intValue(info["FollowNum"])
            counts.fans = Self.intValue(info["FansNum"])
            if let base = info["BaseInfo"] as? [String: Any] {
                counts.nickname = Self.stringValue(base["Name"])
                counts.avatarURL = Self.stringValue(base["Avatar"])
                    ?? Self.stringValue(base["BigAvatar"])
                counts.backgroundURL = Self.stringValue(base["BackgroundImage"])
                if let discovered = Self.stringValue(base["EncryptedUin"]),
                   !discovered.isEmpty {
                    counts.encryptedID = discovered
                    UserDefaults.standard.set(discovered, forKey: "qq.encryptedUin")
                }
            }
            logRead("GetHomepageHeader 字段命中",
                    "FollowNum=\(counts.follows.map(String.init) ?? "无") FansNum=\(counts.fans.map(String.init) ?? "无") Info键=\(Self.keyNames(info))")
        }
        let levelPage = await readCall(
            module: "music.soundPower.SoundPowerSvr",
            method: "QueryLevelDetailPage",
            param: [:], cred: cred)
        if let levelPage {
            counts.todaySeconds = Self.intValue(levelPage["todayLT"])
            // Wire name is `powerInfo` (fix176 field audit:
            // `todayLT` already proved the camelCase wire
            // names); `spInfo`/`power_info` stay as
            // defensive variants, and the nested key list
            // is logged so a miss names its own shape.
            let power = (levelPage["powerInfo"] as? [String: Any])
                ?? (levelPage["spInfo"] as? [String: Any])
                ?? (levelPage["power_info"] as? [String: Any])
            if let power {
                counts.level = Self.intValue(power["level"])
                counts.levelName = Self.stringValue(power["name"])
                counts.levelIconURL = Self.stringValue(power["icon"])
                    ?? Self.stringValue(power["iconUrl"])
                    ?? Self.stringValue(power["icon_url"])
                    ?? Self.stringValue(power["levelIcon"])
                    ?? Self.stringValue(power["level_icon"])
                counts.powerValue = Self.intValue(power["value"])
                    ?? Self.intValue(power["currentValue"])
            }
            logRead("QueryLevelDetailPage 字段命中",
                    "todayLT=\(counts.todaySeconds.map(String.init) ?? "无") level=\(counts.level.map(String.init) ?? "无") 称号=\(counts.levelName ?? "无") icon=\(counts.levelIconURL != nil) power键=\(power.map { Self.keyNames($0) } ?? "无powerInfo") 键=\(Self.keyNames(levelPage))")
        }
        let rule = await readCall(
            module: "music.soundPower.SoundPowerSvr",
            method: "QueryHugevipLevelRule",
            param: [:], cred: cred,
            breakerKey: "QueryHugevipLevelRule")
        if let rule {
            // currentDuration is the settled valid listening
            // duration in minutes (same unit as needDuration
            // in the rule table); converted to seconds here
            // and sanity-checked against todayLT below. A
            // zero beside a positive today figure means the
            // acceleration ledger has not settled for this
            // account, so the report-sum fallback below
            // takes over instead of publishing zero.
            // fix178: search the whole payload, not just
            // the top level — the rule response may nest
            // the duration beside the rule table, and a
            // top-level-only read silently missed it.
            // This ledger is the SVIP acceleration
            // account; a non-SVIP account legitimately
            // reports zero here, which is why the
            // report-sum fallback below exists.
            let rawDuration = Self.findCount(
                in: rule, keys: ["currentDuration", "current_duration"])
            if let minutes = rawDuration, minutes > 0 {
                // Clamp before multiplying (fix178 review):
                // an absurd server value must not overflow.
                counts.totalDurationSeconds = min(minutes, 100_000_000) * 60
            }
            if counts.level == nil {
                counts.level = Self.intValue(rule["level"])
            }
            let ruleCount = (rule["rules"] as? [Any])?.count
                ?? (rule["ruleList"] as? [Any])?.count
            logRead("QueryHugevipLevelRule 字段命中",
                    "currentDuration=\(rawDuration.map(String.init) ?? "无") nextLevelDuration=\(Self.findCount(in: rule, keys: ["nextLevelDuration", "next_level_duration"]).map(String.init) ?? "无") 规则条数=\(ruleCount.map(String.init) ?? "无") 键=\(Self.keyNames(rule))")
        }
        var unitCorrected = false
        if let total = counts.totalDurationSeconds, let today = counts.todaySeconds,
           total > 0, today > total {
            // Unit guard: a cumulative total below today's
            // seconds cannot be minutes; treat the raw
            // value as seconds rather than publish a total
            // smaller than today.
            counts.totalDurationSeconds = total / 60
            unitCorrected = true
            logRead("累计时长单位校正", "currentDuration 按秒口径（今日 \(today) > 累计 \(total)）")
        }
        // Weekly rank/report summaries (fix176): the same
        // ListenReportSvr the plugin's listening-rank page
        // reads, host-direct so the account rows carry a
        // value instead of a bare chevron. Type 2 is the
        // current week (Mon–today); `uin` empty means self.
        let rankPage = await readCall(
            module: "music.individuation.ListenReportSvr",
            method: "GetRank",
            param: ["type": 2, "uin": "", "version": "v2", "token": ""],
            cred: cred)
        if let rankPage {
            let rows = (rankPage["rank"] as? [Any]) ?? []
            if let first = rows.first as? [String: Any] {
                counts.rankTopCount = Self.intValue(first["listenCnt"])
                if let track = first["track"] as? [String: Any] {
                    counts.rankTopTitle = Self.stringValue(track["name"])
                        ?? Self.stringValue(track["title"])
                        ?? Self.stringValue(track["songname"])
                        ?? Self.stringValue(track["songName"])
                    logRead("GetRank 字段命中",
                            "榜首=\(counts.rankTopTitle ?? "无") 次数=\(counts.rankTopCount.map(String.init) ?? "无") 条数=\(rows.count) track键=\(Self.keyNames(track))")
                } else {
                    logRead("GetRank 字段命中",
                            "条数=\(rows.count) 首行键=\(Self.keyNames(first))")
                }
            } else {
                logRead("GetRank 字段命中", "条数=\(rows.count) 键=\(Self.keyNames(rankPage))")
            }
        }
        let weekBar = await readCall(
            module: "music.individuation.ListenReportSvr",
            method: "GetBar",
            param: ["type": 2, "optionType": 1, "token": "", "uin": "", "version": "v2"],
            cred: cred,
            breakerKey: "GetBar本周")
        // fix191：周报载荷自带 availableDates 与 token——年报腿
        // 的 date 形状与 token 以此为准（此前年报 date="yyyy"
        // 12 年全 code=1，周报同参却通，差异只在 type/date）。
        var weekToken = ""
        var weekAvailableDates: [String] = []
        if let weekBar {
            let listenTime = (weekBar["listenTime"] as? [String: Any]) ?? [:]
            // Same multi-shape seconds read as the year
            // leg (fix178 review): an array-shaped week
            // payload must not silently empty the row.
            counts.reportWeekSeconds = Self.barListenSeconds(in: weekBar)
            counts.reportWeekCount = Self.intValue(listenTime["listenCnt"])
                ?? Self.findCount(in: weekBar, keys: ["listenCnt"])
            weekToken = Self.stringValue(weekBar["token"]) ?? ""
            weekAvailableDates = Self.availableDateTexts(in: weekBar)
            logRead("GetBar本周 字段命中",
                    "listenTimeSec=\(counts.reportWeekSeconds.map(String.init) ?? "无") listenCnt=\(counts.reportWeekCount.map(String.init) ?? "无") listenTime键=\(Self.keyNames(listenTime)) 键=\(Self.keyNames(weekBar)) availableDates=\(weekAvailableDates.prefix(6).joined(separator: ",")) token=\(weekToken.isEmpty ? "无" : "有")")
        }
        if counts.totalDurationSeconds == nil || unitCorrected {
            // Cumulative fallback (fix176): sum the official
            // yearly report seconds over the years the
            // report service itself lists as available.
            // This is the listening-report ledger (the
            // figure behind 音乐时光机's cumulative hours),
            // used when the SoundPower acceleration ledger
            // returned nothing usable — or only a
            // unit-corrected figure that may still sit
            // below today's seconds (review fix: take
            // the larger of the two ledgers then).
            if let reportTotal = await readReportCumulativeSeconds(
                cred: cred, token: weekToken, availableDates: weekAvailableDates) {
                counts.totalDurationSeconds = max(
                    counts.totalDurationSeconds ?? 0, reportTotal)
            }
        }
        // The report ledger settles daily, so on a day
        // of heavy listening its cumulative can sit
        // below today's realtime figure; a cumulative
        // below today is impossible, so today floors it
        // (fix178). The weekly report row carries the
        // same settlement lag and says so in the UI.
        if let today = counts.todaySeconds, today > 0,
           (counts.totalDurationSeconds ?? 0) < today {
            counts.totalDurationSeconds = today
            counts.totalIsTodayFloor = true
            logRead("累计时长今日兜底", "报告账累计低于今日实时，累计按今日 \(today) 秒下限（非终身累计，UI 明示今日下限）")
        }
        if counts.follows == nil || counts.fans == nil {
            // Relation lists take the encrypted uin as
            // HostUin: prefer the one this read just
            // discovered over the cookie's (fix173).
            let hostUin = counts.encryptedID ?? cred.encryptedID
            let relations = await readRelationTotals(cred: cred, hostUin: hostUin)
            if counts.follows == nil { counts.follows = relations.follows }
            if counts.fans == nil { counts.fans = relations.fans }
        }
        logRead("官方读侧结果",
                "关注=\(counts.follows.map(String.init) ?? "—") 粉丝=\(counts.fans.map(String.init) ?? "—") 今日=\(counts.todaySeconds.map(String.init) ?? "—") 累计=\(counts.totalDurationSeconds.map(String.init) ?? "—") 等级=\(counts.level.map(String.init) ?? "—") 称号=\(counts.levelName ?? "—") 排行榜首=\(counts.rankTopTitle ?? "—") 本周报告秒=\(counts.reportWeekSeconds.map(String.init) ?? "—")")
        return counts.hasAnyField ? counts : nil
    }

    /// One official read call with a diagnostic line on
    /// failure (interface + wire code / detail). An
    /// expired-session code refreshes credentials once
    /// and retries (fix173). Returns nil instead of
    /// throwing: each leg degrades alone.
    ///
    /// fix241: a `breakerKey` opts the leg into the
    /// must-fail circuit breaker — open breakers stop
    /// asking entirely, a success closes the breaker,
    /// and only final wire-code rejections count
    /// toward opening it (transport failures do not).
    private func readCall(
        module: String, method: String, param: [String: Any], cred: QQCredentials,
        breakerKey: String? = nil, breakerThreshold: Int = 2
    ) async -> [String: Any]? {
        await readCallDetailed(
            module: module, method: method, param: param, cred: cred,
            breakerKey: breakerKey,
            breakerThreshold: breakerThreshold).data
    }

    /// `readCall` plus whether the final failure was a
    /// wire-code rejection (server answered and
    /// refused) versus a transport failure — the
    /// year-ladder breaker counts only the former.
    private func readCallDetailed(
        module: String, method: String, param: [String: Any], cred: QQCredentials,
        breakerKey: String? = nil, breakerThreshold: Int = 2
    ) async -> (data: [String: Any]?, wireRejected: Bool) {
        if let breakerKey,
           let remaining = readBreakerRemaining(key: breakerKey) {
            logRead("\(method) 熔断停问",
                    "\(breakerKey) 约 \(max(1, Int((remaining / 60).rounded()))) 分钟后半开重试，本轮不打")
            return (nil, false)
        }
        do {
            let data = try await musicu(module: module, method: method, param: param, cred: cred)
            if let breakerKey {
                recordReadBreakerSuccess(key: breakerKey)
            }
            return (data, false)
        } catch let error as QQReportError {
            if let code = error.code, Self.expiredSessionCodes.contains(code),
               let refreshed = await credentials(forceRefresh: true) {
                logRead("\(method) 会话过期重试", "code=\(code) 已刷新凭证重试一次")
                do {
                    let data = try await musicu(
                        module: module, method: method, param: param, cred: refreshed)
                    if let breakerKey {
                        recordReadBreakerSuccess(key: breakerKey)
                    }
                    return (data, false)
                } catch let retryError as QQReportError {
                    logRead("\(method) 重试失败",
                            "code=\(retryError.code.map(String.init) ?? "无") \(retryError.detail)")
                    if let breakerKey, retryError.code != nil {
                        recordReadBreakerWireFailure(
                            key: breakerKey, threshold: breakerThreshold)
                    }
                    return (nil, retryError.code != nil)
                } catch {
                    logRead("\(method) 重试失败", "请求未完成")
                    return (nil, false)
                }
            }
            logRead("\(method) 失败", "code=\(error.code.map(String.init) ?? "无") \(error.detail)")
            if let breakerKey, error.code != nil {
                recordReadBreakerWireFailure(
                    key: breakerKey, threshold: breakerThreshold)
            }
            return (nil, error.code != nil)
        } catch {
            logRead("\(method) 失败", "请求未完成")
            return (nil, false)
        }
    }

    private func logRead(_ message: String, _ detail: String) {
        DiagnosticLogStore.shared.append(
            level: .info, category: "QQ 官方读侧", message: message,
            detail: detail, runCategory: .network)
    }

    /// Sorted top-level key names of a response object
    /// (names only, capped) for field-hit diagnostics.
    private static func keyNames(_ dict: [String: Any]) -> String {
        dict.keys.sorted().prefix(24).joined(separator: ",")
    }

    private func readTodaySeconds(cred: QQCredentials) async -> Int? {
        await readTodaySecondsDetailed(cred: cred).value
    }

    /// Today-seconds read that separates the three
    /// outcomes the old nil conflated (fix266):
    /// a value, an expired session that forced
    /// renewal could not heal (`expiredUnrecovered`,
    /// the segment must queue, not send), and any
    /// other unreadable answer (network / shape —
    /// sending proceeds as before).
    private func readTodaySecondsDetailed(
        cred: QQCredentials
    ) async -> (value: Int?, expiredUnrecovered: Bool) {
        await ensureDeviceBootstrap()
        do {
            let data = try await musicuRefreshing(
                module: "music.soundPower.SoundPowerSvr",
                method: "QueryLevelDetailPage",
                param: [:], cred: cred)
            return (Self.intValue(data["todayLT"]), false)
        } catch let error as QQReportError {
            let expired = error.code.map(Self.expiredSessionCodes.contains) ?? false
            return (nil, expired)
        } catch {
            return (nil, false)
        }
    }

    /// Lifetime listening seconds from the official
    /// yearly reports (fix176 cumulative fallback): the
    /// year report (`GetBar` type 4) lists its available
    /// years; each year's `listenTimeSec` is that year's
    /// settled total, so the sum is the report-ledger
    /// cumulative. Years are read sequentially and
    /// capped; any year that fails is skipped and named
    /// in the log, and a zero sum publishes nothing.
    private func readReportCumulativeSeconds(
        cred: QQCredentials, token: String, availableDates: [String]
    ) async -> Int? {
        // fix191: the year leg used to send date="yyyy" with an
        // empty token and every year answered code=1, while
        // the week leg (type 2, no date) with the same envelope
        // succeeded and its payload carries availableDates plus
        // a token. The year leg now probes date shapes in a
        // bounded ladder on the current year — the verbatim
        // availableDates entry first, then yyyy0101, numeric
        // year, dateless, yyyy-01-01, and the legacy "yyyy"
        // last — carrying the week payload's token, stops at
        // the first shape the server answers, and applies that
        // shape to every year. The winning shape is logged so
        // a device log proves which wire form the official
        // service accepts.
        // fix241: the year leg breaks as a whole ladder
        // (threshold 1 — a full ladder of wire
        // rejections is conclusive), never mid-ladder.
        if let remaining = readBreakerRemaining(key: "GetBar年报") {
            logRead("GetBar年报 熔断停问",
                    "约 \(max(1, Int((remaining / 60).rounded()))) 分钟后半开重试，本轮不打形状阶梯")
            return nil
        }
        let currentYear = Calendar.current.component(.year, from: Date())
        let yearSecondsCap = 366 * 24 * 3_600

        func yearParam(year: Int, shape: YearDateShape) -> [String: Any] {
            var param: [String: Any] = ["type": 4, "optionType": 1,
                                        "token": token, "uin": "", "version": "v2"]
            switch shape {
            case .verbatim(let text):
                param["date"] = text
            case .compactDay:
                param["date"] = String(format: "%04d0101", year)
            case .numericYear:
                param["date"] = year
            case .dateless:
                break
            case .dashedDay:
                param["date"] = String(format: "%04d-01-01", year)
            case .bareYear:
                param["date"] = String(year)
            }
            return param
        }

        func shapeLabel(_ shape: YearDateShape) -> String {
            switch shape {
            case .verbatim(let text): return "verbatim(\(text))"
            case .compactDay: return "yyyy0101"
            case .numericYear: return "numericYear"
            case .dateless: return "dateless"
            case .dashedDay: return "yyyy-01-01"
            case .bareYear: return "yyyy"
            }
        }

        var ladder: [YearDateShape] = []
        if let verbatim = availableDates.first(where: { $0.contains(String(currentYear)) }) {
            ladder.append(.verbatim(verbatim))
        }
        ladder.append(.compactDay)
        ladder.append(.numericYear)
        ladder.append(.dateless)
        ladder.append(.dashedDay)
        ladder.append(.bareYear)

        var winningShape: YearDateShape?
        var currentYearBar: [String: Any]?
        var ladderWireRejected = false
        for shape in ladder {
            if Task.isCancelled { return nil }
            let outcome = await readCallDetailed(
                module: "music.individuation.ListenReportSvr",
                method: "GetBar",
                param: yearParam(year: currentYear, shape: shape),
                cred: cred)
            if outcome.wireRejected {
                ladderWireRejected = true
            }
            if let bar = outcome.data {
                winningShape = shape
                currentYearBar = bar
                logRead("GetBar年报形状命中",
                        "形状=\(shapeLabel(shape)) token=\(token.isEmpty ? "无" : "有") 键=\(Self.keyNames(bar))")
                break
            }
        }
        guard let shape = winningShape, let firstBar = currentYearBar else {
            logRead("GetBar年报全形状失败",
                    "阶梯=\(ladder.map(shapeLabel).joined(separator: ",")) 全部无响应，累计维持今日下限兜底并明示口径")
            if ladderWireRejected {
                recordReadBreakerWireFailure(key: "GetBar年报", threshold: 1)
            }
            return nil
        }
        recordReadBreakerSuccess(key: "GetBar年报")

        var years = Self.reportYears(in: firstBar)
        if years.isEmpty {
            years = Self.reportYears(fromTexts: availableDates)
        }
        if years.isEmpty {
            years = (0..<12).map { String(currentYear - $0) }
        }
        var total = 0
        var settledYears: [String] = []
        var failedYears: [String] = []
        var emptyStreak = 0
        for yearText in years {
            if Task.isCancelled { return nil }
            guard let year = Int(yearText) else { continue }
            let bar: [String: Any]?
            if year == currentYear {
                bar = firstBar
            } else {
                // Verbatim entries are per-year texts; a
                // verbatim win for the current year maps to
                // the same year's entry when listed, else
                // falls back to the compact-day form.
                let yearShape: YearDateShape
                if case .verbatim = shape,
                   let entry = availableDates.first(where: { $0.contains(yearText) }) {
                    yearShape = .verbatim(entry)
                } else if case .verbatim = shape {
                    yearShape = .compactDay
                } else {
                    yearShape = shape
                }
                bar = await readCall(
                    module: "music.individuation.ListenReportSvr",
                    method: "GetBar",
                    param: yearParam(year: year, shape: yearShape),
                    cred: cred)
            }
            if let bar, let seconds = Self.barListenSeconds(in: bar), seconds > 0 {
                let clamped = min(seconds, yearSecondsCap)
                total += clamped
                settledYears.append("\(yearText)=\(clamped)")
                emptyStreak = 0
            } else {
                failedYears.append(yearText)
                emptyStreak += 1
                if !settledYears.isEmpty, emptyStreak >= 3 { break }
            }
        }
        logRead("累计时长报告汇总",
                "形状=\(shapeLabel(shape)) 年份秒数=\(settledYears.joined(separator: ",")) 失败年=\(failedYears.joined(separator: ",")) 合计=\(total)")
        return total > 0 ? total : nil
    }

    private enum YearDateShape {
        case verbatim(String)
        case compactDay
        case numericYear
        case dateless
        case dashedDay
        case bareYear
    }

    /// Verbatim availableDates entry texts (fix191): the
    /// year leg replays these exact strings as `date`
    /// before trying synthesized shapes.
    private static func availableDateTexts(in bar: [String: Any]) -> [String] {
        let raw = (bar["availableDates"] as? [Any])
            ?? (bar["availableDate"] as? [Any])
            ?? (bar["dates"] as? [Any])
            ?? []
        var texts: [String] = []
        for entry in raw {
            if let dict = entry as? [String: Any] {
                if let text = stringValue(dict["date"]) ?? stringValue(dict["year"])
                    ?? stringValue(dict["value"]) ?? stringValue(dict["name"]) {
                    texts.append(text)
                }
            } else if let text = stringValue(entry) {
                texts.append(text)
            } else if let number = intValue(entry) {
                texts.append(String(number))
            }
        }
        return texts
    }

    private static func reportYears(fromTexts texts: [String]) -> [String] {
        var years: [String] = []
        for text in texts {
            var digits = ""
            for character in text {
                if character.isNumber {
                    digits.append(character)
                    if digits.count == 4 { break }
                } else if !digits.isEmpty {
                    break
                }
            }
            if digits.count == 4, !years.contains(digits) {
                years.append(digits)
            }
        }
        return years
    }

    /// Years a GetBar payload lists as available
    /// (fix178): entries may be bare years, date
    /// strings, numbers, or objects carrying the year
    /// under `date`/`year`/`value`/`name`; the first
    /// four-digit year in each entry wins.
    private static func reportYears(in bar: [String: Any]) -> [String] {
        let raw = (bar["availableDates"] as? [Any])
            ?? (bar["availableDate"] as? [Any])
            ?? (bar["dates"] as? [Any])
            ?? []
        var years: [String] = []
        for entry in raw {
            let text: String?
            if let dict = entry as? [String: Any] {
                text = stringValue(dict["date"]) ?? stringValue(dict["year"])
                    ?? stringValue(dict["value"]) ?? stringValue(dict["name"])
            } else {
                text = stringValue(entry)
            }
            guard let text, text.count >= 4,
                  let year = Int(text.prefix(4)), year >= 2000 else { continue }
            let yearText = String(text.prefix(4))
            if !years.contains(yearText) { years.append(yearText) }
        }
        years.sort()
        if years.count > 20 { years = Array(years.suffix(20)) }
        return years
    }

    /// Settled listening seconds of one GetBar payload
    /// (fix178): the `listenTime` object form first,
    /// then a `listenTime` bar array summed, then any
    /// nested `listenTimeSec` in the payload.
    private static func barListenSeconds(in bar: [String: Any]) -> Int? {
        if let listenTime = bar["listenTime"] as? [String: Any],
           let seconds = intValue(listenTime["listenTimeSec"]) {
            return seconds
        }
        if let bars = bar["listenTime"] as? [Any] {
            // Clamp each bar before summing (fix178
            // review): absurd server values must not
            // overflow the accumulator.
            let entryCap = 366 * 24 * 3_600
            var sum = 0
            var found = false
            for entry in bars {
                if let dict = entry as? [String: Any],
                   let seconds = intValue(dict["listenTimeSec"]) {
                    sum += min(max(seconds, 0), entryCap)
                    if sum > 40 * entryCap { sum = 40 * entryCap }
                    found = true
                }
            }
            if found { return sum }
        }
        return findCount(in: bar, keys: ["listenTimeSec", "listen_time_sec"])
    }

    // MARK: - Relation lists (fix173)

    /// One row of a QQ relation list （关注歌手 / 关注用户 /
    /// 粉丝 / 好友）.
    struct QQRelationEntry: Sendable, Identifiable {
        var id: String
        var name: String
        var avatarURL: String?
        var detail: String?
        var artistMID: String?
    }

    struct QQRelationPage: Sendable {
        var entries: [QQRelationEntry]
        var total: Int?
        var hasMore: Bool
        var nextPos: String
    }

    enum QQRelationKind: String, Sendable {
        case singers, users, fans, friends
    }

    /// Relation totals for the account-card fallback:
    /// follows = followed singers + followed users,
    /// fans = fans list total. Each leg degrades alone.
    private func readRelationTotals(
        cred: QQCredentials, hostUin: String
    ) async -> (follows: Int?, fans: Int?) {
        var follows: Int?
        let singers = await relationPage(
            kind: .singers, from: 0, size: 1, pos: "", cred: cred, hostUin: hostUin)
        let users = await relationPage(
            kind: .users, from: 0, size: 1, pos: "", cred: cred, hostUin: hostUin)
        if let singerTotal = singers?.total, let userTotal = users?.total {
            follows = singerTotal + userTotal
        } else {
            follows = singers?.total ?? users?.total
        }
        let fans = await relationPage(
            kind: .fans, from: 0, size: 1, pos: "", cred: cred, hostUin: hostUin)
        logRead("关系列表总数兜底",
                "歌手=\(singers?.total.map(String.init) ?? "无") 用户=\(users?.total.map(String.init) ?? "无") 粉丝=\(fans?.total.map(String.init) ?? "无")")
        return (follows, fans?.total)
    }

    /// One page of a relation list through the official
    /// RelationList / Friendship endpoints.
    func relationPage(
        kind: QQRelationKind, from: Int, size: Int, pos: String
    ) async -> QQRelationPage? {
        guard let cred = await credentials() else { return nil }
        await ensureDeviceBootstrap()
        return await relationPage(kind: kind, from: from, size: size, pos: pos, cred: cred)
    }

    private func relationPage(
        kind: QQRelationKind, from: Int, size: Int, pos: String, cred: QQCredentials,
        hostUin: String? = nil
    ) async -> QQRelationPage? {
        let hostUin = (hostUin?.isEmpty == false ? hostUin! : nil)
            ?? (cred.encryptedID.isEmpty ? cred.musicID : cred.encryptedID)
        let module: String
        let method: String
        let param: [String: Any]
        switch kind {
        case .singers:
            module = "music.concern.RelationList"
            method = "GetFollowSingerList"
            // Plugin-identical singer-list shape (fix173):
            // {HostUin, From, Size} only.
            param = ["HostUin": hostUin, "From": from, "Size": size]
        case .users:
            module = "music.concern.RelationList"
            method = "GetFollowUserList"
            param = ["HostUin": hostUin, "MID": "", "From": from, "Size": size, "FromPos": pos]
        case .fans:
            module = "music.concern.RelationList"
            method = "GetFansList"
            param = ["HostUin": hostUin, "From": from, "Size": size, "FromPos": pos]
        case .friends:
            module = "music.homepage.Friendship"
            method = "GetFriendList"
            param = ["Page": from, "PageSize": size]
        }
        guard let data = await readCall(module: module, method: method, param: param, cred: cred) else {
            return nil
        }
        if kind == .friends {
            let rows = (data["Friends"] as? [[String: Any]]) ?? []
            let entries = rows.compactMap { row -> QQRelationEntry? in
                guard let name = Self.stringValue(row["UserName"]), !name.isEmpty else { return nil }
                let id = Self.stringValue(row["EncryptUin"]) ?? name
                return QQRelationEntry(
                    id: "friend-\(id)", name: name,
                    avatarURL: Self.stringValue(row["AvatarUrl"]),
                    detail: nil, artistMID: nil)
            }
            let hasMore = (Self.intValue(data["HasMore"]) ?? 0) != 0
            logRead("GetFriendList 字段命中", "条数=\(entries.count) HasMore=\(hasMore) 键=\(Self.keyNames(data))")
            return QQRelationPage(entries: entries, total: nil, hasMore: hasMore, nextPos: "")
        }
        let rows = (data["List"] as? [[String: Any]]) ?? []
        let entries = rows.compactMap { row -> QQRelationEntry? in
            guard let name = Self.stringValue(row["Name"]), !name.isEmpty else { return nil }
            let mid = Self.stringValue(row["MID"])
            let encUin = Self.stringValue(row["EncUin"])
            let id = mid ?? encUin ?? name
            var detail = Self.stringValue(row["Desc"])
            if let fanNum = Self.intValue(row["FanNum"]), fanNum > 0 {
                detail = (detail?.isEmpty == false ? detail! + " · " : "") + "\(fanNum) 粉丝"
            }
            return QQRelationEntry(
                id: "\(kind.rawValue)-\(id)", name: name,
                avatarURL: Self.stringValue(row["AvatarUrl"]),
                detail: detail,
                artistMID: kind == .singers ? mid : nil)
        }
        let hasMore = (data["HasMore"] as? Bool)
            ?? ((Self.intValue(data["HasMore"]) ?? 0) != 0)
        let total = Self.intValue(data["Total"])
        logRead("\(method) 字段命中",
                "条数=\(entries.count) Total=\(total.map(String.init) ?? "无") HasMore=\(hasMore) 键=\(Self.keyNames(data))")
        return QQRelationPage(
            entries: entries, total: total, hasMore: hasMore,
            nextPos: Self.stringValue(data["LastPos"]) ?? "")
    }

    // MARK: - Device bootstrap (fix173)

    private var deviceBootstrapTask: Task<Void, Never>?

    /// Establishes the Android device identity the
    /// official endpoints expect: QIMEI (24 h validity)
    /// plus a GetSession uid/sid pair, persisted across
    /// launches. Mirrors the QQ plugin's readyDevice
    /// bootstrap; failures degrade to the previous
    /// empty-QIMEI profile and land a diagnostic line
    /// instead of blocking the read.
    func ensureDeviceBootstrap() async {
        if let deviceBootstrapTask {
            await deviceBootstrapTask.value
            return
        }
        let task = Task { await self.performDeviceBootstrap() }
        deviceBootstrapTask = task
        await task.value
        deviceBootstrapTask = nil
    }

    private func performDeviceBootstrap() async {
        let defaults = UserDefaults.standard
        let expiry = defaults.double(forKey: "qq.deviceQIMEIExpiry")
        let hasQIMEI = !(defaults.string(forKey: "qq.deviceQIMEI") ?? "").isEmpty
            && expiry > Date().timeIntervalSince1970
        if !hasQIMEI {
            await fetchQIMEI(date: Date())
        }
        // Always run the session leg (fix173): a persisted
        // uid/sid from an earlier day must not ride the
        // comm stale — ensureSession returns the cached
        // pair same-day and refreshes it otherwise.
        if let cred = await credentials() {
            _ = try? await ensureSession(cred: cred)
        }
        let qimeiNow = !(defaults.string(forKey: "qq.deviceQIMEI") ?? "").isEmpty
        let uidNow = !(defaults.string(forKey: "qq.reportSessionUID") ?? "").isEmpty
        let sidNow = !(defaults.string(forKey: "qq.reportSessionSID") ?? "").isEmpty
        logRead("设备引导结果",
                "QIMEI=\(qimeiNow ? "有" : "无") uid=\(uidNow ? "有" : "无") sid=\(sidNow ? "有" : "无")")
    }

    private func fetchQIMEI(date: Date) async {
        let ts = Int(date.timeIntervalSince1970)
        let appKey = "0AND0HD6FE4HY80F"
        let key = Self.randomHex(16)
        let nonce = Self.randomHex(16)
        let extra = "{\"appKey\":\"\(appKey)\"}"
        let payload = qimeiPayload(date: date, appKey: appKey)
        guard let wrapped = try? PluginCrypto.rsa(
                Data(key.utf8), publicKey: Self.qimeiRSAPublicKeyDER, padding: "pkcs1"),
              let cipher = try? PluginCrypto.cipher(
                Data(payload.utf8),
                PluginCrypto.CipherOptions(
                    algorithm: "aes", mode: "cbc", encrypt: true,
                    key: Data(key.utf8), iv: Data(key.utf8), padding: true))
        else {
            logRead("QIMEI 获取失败", "本地加密失败")
            return
        }
        let wrappedKey = wrapped.base64EncodedString()
        let params = cipher.base64EncodedString()
        let sign = Self.md5Hex(wrappedKey + params + String(ts * 1000) + nonce + "ZdJqM15EeO2zWc08" + extra)
        let body: [String: Any] = [
            "app": 0, "os": 1,
            "qimeiParams": [
                "key": wrappedKey, "params": params, "time": String(ts),
                "nonce": nonce, "sign": sign, "extra": extra,
            ],
        ]
        guard let url = URL(string: "https://api.tencentmusic.com/tme/trpc/proxy") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("GetQimei", forHTTPHeaderField: "method")
        request.setValue("trpc.tme_datasvr.qimeiproxy.QimeiProxy", forHTTPHeaderField: "service")
        request.setValue("qimei_qq_android", forHTTPHeaderField: "appid")
        request.setValue(
            Self.md5Hex("qimei_qq_androidpzAuCmaFAaFaHrdakPjLIEqKrGnSOOvH" + String(ts)),
            forHTTPHeaderField: "sign")
        request.setValue("QQMusic", forHTTPHeaderField: "User-Agent")
        request.setValue(String(ts), forHTTPHeaderField: "timestamp")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // fix222 面 C：QIMEI 为上报设备标识前置请求，
            // 归 reporting 桶。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .reporting, bytesIn: Int64(data.count),
                bytesOut: Int64(request.httpBody?.count ?? 0),
                failed: status != 200)
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            var inner = root?["data"] as? [String: Any]
            if inner == nil, let text = root?["data"] as? String,
               let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
                inner = parsed
            }
            let fields = (inner?["data"] as? [String: Any]) ?? inner
            let q16 = fields.flatMap { Self.stringValue($0["q16"]) } ?? ""
            let q36 = fields.flatMap { Self.stringValue($0["q36"]) } ?? ""
            guard status == 200, !q16.isEmpty, !q36.isEmpty else {
                // Clock-skew retry once with the server date,
                // mirroring the plugin bootstrap.
                if let dateHeader = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date"),
                   let serverDate = Self.httpDate(dateHeader),
                   abs(serverDate.timeIntervalSince(date)) > 300 {
                    await fetchQIMEI(date: serverDate)
                    return
                }
                logRead("QIMEI 获取失败", "HTTP \(status) q16=\(!q16.isEmpty) q36=\(!q36.isEmpty)")
                return
            }
            let defaults = UserDefaults.standard
            defaults.set(q16, forKey: "qq.deviceQIMEI")
            defaults.set(q36, forKey: "qq.deviceQIMEI36")
            defaults.set(Date().timeIntervalSince1970 + 86_400, forKey: "qq.deviceQIMEIExpiry")
            logRead("QIMEI 已获取", "有效期 24 小时")
        } catch {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .reporting, bytesIn: 0,
                bytesOut: Int64(request.httpBody?.count ?? 0),
                failed: true)
            logRead("QIMEI 获取失败", "网络请求失败")
        }
    }

    private func qimeiPayload(date: Date, appKey: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM"
        let month = formatter.string(from: date)
        let beaconDate = month + "-01" + String(Int.random(in: 100_000...999_999))
            + "." + String(Int.random(in: 100_000_000...999_999_999))
        let dated: Set<Int> = [1, 2, 13, 14, 17, 18, 21, 22, 25, 26, 29, 30, 33, 34, 37, 38]
        var beacon = ""
        for i in 1...40 {
            let value: String
            if i == 3 { value = "0000000000000000" }
            else if i == 4 { value = Self.randomHex(16).replacingOccurrences(of: "0", with: "1") }
            else if dated.contains(i) { value = beaconDate }
            else { value = String(Int.random(in: 0...9_999)) }
            beacon += "k\(i):\(value);"
        }
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let uptime = formatter.string(
            from: date.addingTimeInterval(-Double(Int.random(in: 0...14_400))))
        let reserved = "{\"harmony\":\"0\",\"clone\":\"0\",\"containe\":\"\",\"oz\":\"UhYmelwouA+V2nPWbOvLTgN2/m8jwGB+yUB5v9tysQg=\",\"oo\":\"Xecjt+9S1+f8Pz2VLSxgpw==\",\"kelong\":\"0\",\"uptimes\":\"\(uptime)\",\"multiUser\":\"0\",\"bod\":\"Xiaomi\",\"dv\":\"sagit\",\"firstLevel\":\"\",\"manufact\":\"Xiaomi\",\"name\":\"MI 6\",\"host\":\"se.infra\",\"kernel\":\"\(deviceKernel())\"}"
        let payload: [String: Any] = [
            "androidId": androidID(), "platformId": 1, "appKey": appKey,
            "appVersion": "14.9.0.8", "beaconIdSrc": beacon, "brand": "Xiaomi",
            "channelId": "10003505", "cid": "", "imei": deviceIMEI(), "imsi": "",
            "mac": "", "model": "MI 6", "networkType": "unknown", "oaid": "",
            "osVersion": "Android 10,level 29", "qimei": "", "qimei36": "",
            "sdkVersion": "1.2.13.6", "targetSdkVersion": "33", "audit": "",
            "userId": "{}", "packageId": "com.tencent.qqmusic",
            "deviceType": "Phone", "sdkName": "", "reserved": reserved,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func deviceIMEI() -> String {
        persisted("qq.deviceIMEI") {
            String((0..<15).map { _ in Character(String(Int.random(in: 0...9))) })
        }
    }

    private func deviceKernel() -> String {
        persisted("qq.deviceKernel") {
            "Linux 5.4.0-54-generic-\(Self.randomHex(8)) (android-build@google.com)"
        }
    }

    private static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    private static let qimeiRSAPublicKeyDER =
        "MIGJAoGBAMQjGDCi61/CgnFwZB552A/sUb2poi5LSrN9HyBaSuRNkozaJYefZqNCkFFmMxKhJ/r4oka9qvY5GEF+kNfJW1kIqmotD4UuSmdwKUpUisHC/o8fJS+4JvSshquaAOfOR9ACpW58S1HriJrMYMpq28n3LoH00xsd10ZIBSZFMKsdAgMBAAE="

    // MARK: - Identity and vkey resolution

    private func resolveIdentity(
        song: QQReportSong, cred: QQCredentials
    ) async throws -> (songMid: String, numericID: Int, mediaMid: String?) {
        var songMid = song.songMid.trimmingCharacters(in: .whitespacesAndNewlines)
        var numericID = song.numericID
        var mediaMid = song.mediaMid?.trimmingCharacters(in: .whitespacesAndNewlines)
        if mediaMid?.isEmpty == true { mediaMid = nil }
        if numericID == nil, !songMid.isEmpty, songMid.allSatisfy(\.isNumber) {
            numericID = Int(songMid)
            songMid = ""
        }
        if songMid.isEmpty, let numericID {
            // fix223 B4: reverse-hit the persisted
            // songMid→numericID map before paying a
            // network reverse lookup.
            if let cachedMid = cachedSongMid(numericID: numericID) {
                songMid = cachedMid
            } else {
                songMid = try await resolveSongMid(numericID: numericID, cred: cred)
                cacheNumericID(numericID, songMid: songMid)
            }
        }
        guard !songMid.isEmpty else {
            throw QQReportError(detail: "歌曲缺少 songmid")
        }
        if mediaMid == nil {
            mediaMid = cachedMediaMid(songMid: songMid)
        }
        if let numericID, numericID > 0, mediaMid != nil {
            return (songMid, numericID, mediaMid)
        }
        if let cached = cachedNumericID(songMid: songMid), mediaMid != nil {
            return (songMid, cached, mediaMid)
        }
        // Detail fetch fills whichever of numeric id /
        // mediaMid is still missing (the vkey filenames
        // need the mediaMid; the report needs the numeric
        // id). When the numeric id is already known a
        // detail failure only loses the mediaMid, so it
        // degrades instead of failing the identity.
        let knownNumeric = numericID ?? cachedNumericID(songMid: songMid)
        let data: [String: Any]
        do {
            data = try await musicu(
                module: "music.pf_song_detail_svr", method: "get_song_detail_yqq",
                param: ["song_type": 0, "song_mid": songMid], cred: cred)
        } catch {
            if let knownNumeric, knownNumeric > 0 {
                log(.info, "QQ 歌曲详情补取失败",
                    "songmid=\(songMid) 数字编号已知、mediaMid 未补到（\(describe(error))），vkey 按 songmid 文件名补取")
                return (songMid, knownNumeric, mediaMid)
            }
            throw error
        }
        guard let trackInfo = data["track_info"] as? [String: Any] else {
            if let knownNumeric, knownNumeric > 0 {
                return (songMid, knownNumeric, mediaMid)
            }
            throw QQReportError(detail: "歌曲详情未返回数字编号")
        }
        if let detailMid = trackInfo["mid"] as? String,
           !detailMid.isEmpty, detailMid != songMid {
            throw QQReportError(detail: "歌曲详情编号与 songmid 不一致")
        }
        if mediaMid == nil {
            mediaMid = Self.mediaMid(fromTrackInfo: trackInfo)
            if let mediaMid { cacheMediaMid(mediaMid, songMid: songMid) }
        }
        guard let resolved = Self.intValue(trackInfo["id"]) ?? knownNumeric,
              resolved > 0 else {
            throw QQReportError(detail: "歌曲详情未返回数字编号")
        }
        cacheNumericID(resolved, songMid: songMid)
        return (songMid, resolved, mediaMid)
    }

    /// mediaMid by songMid (fix223 B4): persisted
    /// like the numericID map so a relaunch does
    /// not re-pay the detail fetch per song; the
    /// in-memory map fronts it within a session.
    private var mediaMidCache: [String: String] = [:]

    private func cachedMediaMid(songMid: String) -> String? {
        if let cached = mediaMidCache[songMid] { return cached }
        let map = UserDefaults.standard.dictionary(forKey: "qq.reportMediaMids") ?? [:]
        guard let value = map[songMid] as? String, !value.isEmpty else { return nil }
        mediaMidCache[songMid] = value
        return value
    }

    private func cacheMediaMid(_ mediaMid: String, songMid: String) {
        mediaMidCache[songMid] = mediaMid
        let defaults = UserDefaults.standard
        var map = defaults.dictionary(forKey: "qq.reportMediaMids") ?? [:]
        map[songMid] = mediaMid
        if map.count > 200 {
            map = Dictionary(uniqueKeysWithValues: Array(map.prefix(200)))
        }
        defaults.set(map, forKey: "qq.reportMediaMids")
    }

    private func cachedSongMid(numericID: Int) -> String? {
        let map = UserDefaults.standard.dictionary(forKey: "qq.reportSongIDs") ?? [:]
        for (mid, value) in map {
            if (value as? NSNumber)?.intValue == numericID { return mid }
        }
        return nil
    }

    private static func mediaMid(fromTrackInfo trackInfo: [String: Any]) -> String? {
        if let file = trackInfo["file"] as? [String: Any] {
            for key in ["media_mid", "strMediaMid", "mediaMid"] {
                if let value = stringValue(file[key]), !value.isEmpty { return value }
            }
        }
        for key in ["strMediaMid", "media_mid", "mediaMid"] {
            if let value = stringValue(trackInfo[key]), !value.isEmpty { return value }
        }
        return nil
    }

    private func resolveSongMid(numericID: Int, cred: QQCredentials) async throws -> String {
        let data = try await musicu(
            module: "music.trackInfo.UniformRuleCtrl", method: "CgiGetTrackInfo",
            param: ["ids": [numericID]], cred: cred)
        let tracks = (data["tracks"] as? [[String: Any]]) ?? []
        guard let track = tracks.first else {
            throw QQReportError(detail: "编号反查未返回歌曲")
        }
        for key in ["mid", "songmid", "song_mid"] {
            if let mid = track[key] as? String, !mid.isEmpty { return mid }
        }
        throw QQReportError(detail: "编号反查未返回 songmid")
    }

    /// Account-bound vkey fetch for custom/cache streams,
    /// mirroring the QQ plugin's vkeyResult plain path
    /// (fix173): filenames built from the mediaMid pref,
    /// comm.authst = loginKey (qm_keyst first), g_tk from
    /// the gtk key (qqmusic_key first), GET transport
    /// with the web profile. The earlier host shape
    /// (songmid-only filenames, musickey-first authst,
    /// POST + Android UA) is what the 2026-12-20 log
    /// showed failing on every QQ segment. Every failure
    /// lands a named line (interface / HTTP / wire codes
    /// / per-file results / uin echo) so the next device
    /// log names the exact rejection.
    private func fetchVKey(songMid: String, mediaMid: String?, cred: QQCredentials) async -> String? {
        let cacheKey = "\(songMid)|\(mediaMid ?? "")"
        if let cached = vkeyCache[cacheKey],
           Date().timeIntervalSince(cached.fetchedAt) < 15 * 60 {
            return cached.vkey
        }
        // fix223 B4: bound the per-songMid vkey
        // cache — expired entries and the failure
        // cooldowns prune on access so a long
        // session cannot grow them without bound.
        if vkeyCache.count > 64 {
            vkeyCache = vkeyCache.filter {
                Date().timeIntervalSince($0.value.fetchedAt) < 15 * 60
            }
        }
        if vkeyFailureCooldownUntil.count > 64 {
            vkeyFailureCooldownUntil = vkeyFailureCooldownUntil.filter {
                $0.value > Date()
            }
        }
        if let until = vkeyFailureCooldownUntil[cacheKey], until > Date() {
            log(.info, "QQ vkey 补取冷却中",
                "songmid=\(songMid) 上次补取失败冷却未过，本段不上报")
            return nil
        }
        let pref = (mediaMid?.isEmpty == false) ? mediaMid! : songMid
        var filenames: [String] = []
        for (prefix, ext) in [("M500", "mp3"), ("M800", "mp3"), ("C400", "m4a"), ("RS02", "mp3")] {
            for name in ["\(prefix)\(songMid)\(pref).\(ext)", "\(prefix)\(pref).\(ext)",
                         "\(prefix)\(songMid)\(songMid).\(ext)", "\(prefix)\(songMid).\(ext)"]
            where !filenames.contains(name) {
                filenames.append(name)
            }
        }
        let guid = deviceGUID()
        let vkeyParam: [String: Any] = [
            "filename": filenames, "guid": guid,
            "songmid": filenames.map { _ in songMid },
            "songtype": filenames.map { _ in 0 },
            "uin": cred.musicID, "loginflag": 1, "platform": "20",
        ]
        let payload: [String: Any] = [
            "comm": [
                "uin": Int(cred.musicID) ?? 0, "format": "json",
                "ct": 19, "cv": 0, "g_tk": Self.gtk(cred.gtkKey),
                "authst": cred.loginKey,
            ],
            "req": [
                "module": "CDN.SrfCdnDispatchServer", "method": "GetCdnDispatch",
                "param": ["guid": guid, "calltype": 0, "userip": ""],
            ],
            "req_0": [
                "module": "vkey.GetVkeyServer", "method": "CgiGetVkey",
                "param": vkeyParam,
            ],
        ]
        func extractVKey(from infos: [[String: Any]]) -> (vkey: String, index: Int)? {
            for (index, info) in infos.enumerated() {
                if let vkey = info["vkey"] as? String, !vkey.isEmpty {
                    return (vkey, index)
                }
                if let purl = info["purl"] as? String, !purl.isEmpty,
                   let components = URLComponents(string: purl),
                   let vkey = components.queryItems?.first(where: { $0.name == "vkey" })?.value,
                   !vkey.isEmpty {
                    return (vkey, index)
                }
            }
            return nil
        }
        func fetchViaAndroidMusicu() async -> (vkey: String?, detail: String?) {
            do {
                let data = try await musicu(
                    module: "vkey.GetVkeyServer", method: "CgiGetVkey",
                    param: vkeyParam, cred: cred)
                guard let infos = data["midurlinfo"] as? [[String: Any]] else {
                    return (nil, "Android 兜底缺少 midurlinfo")
                }
                if let hit = extractVKey(from: infos) {
                    return (hit.vkey, "命中文件名序号=\(hit.index)")
                }
                let results = infos.map { Self.intValue($0["result"]).map(String.init) ?? "无" }
                    .joined(separator: ",")
                let echoed = Self.stringValue(data["uin"])
                return (nil, "Android 兜底 results=[\(results)] uin=\(echoed ?? "无")")
            } catch {
                return (nil, "Android 兜底失败（\(describe(error))）")
            }
        }
        func fail(_ reason: String, transport: Bool) -> String? {
            vkeyFailureCooldownUntil[cacheKey] =
                Date().addingTimeInterval(transport ? 300 : 3_600)
            log(.warning, "QQ vkey 补取失败",
                "接口=vkey.GetVkeyServer/CgiGetVkey songmid=\(songMid) mediaMid=\(mediaMid != nil ? "有" : "无") 文件名数=\(filenames.count) \(reason)")
            return nil
        }
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload),
              let encoded = String(decoding: payloadData, as: UTF8.self)
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg?format=json&data=\(encoded)") else {
            return fail("请求构造失败", transport: true)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue(Self.firefoxUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        request.setValue(cred.cookieHeader, forHTTPHeaderField: "Cookie")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // fix222 面 C：QQ vkey 补取归 other 桶（解析
            // 补取流量，非上报本体）。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0, bytesOut: 0,
                failed: !Task.isCancelled)
            if Task.isCancelled {
                log(.info, "QQ vkey 补取取消", "songmid=\(songMid) 请求被取消")
                return nil
            }
            return fail("网络请求失败", transport: true)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other, bytesIn: Int64(data.count), bytesOut: 0,
            failed: status != 200)
        guard status == 200 else {
            return fail("HTTP \(status)", transport: true)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return fail("HTTP 200 响应不是 JSON 对象", transport: true)
        }
        let topCode = Self.intValue(root["code"]) ?? 0
        let block = root["req_0"] as? [String: Any]
        let reqCode = block.flatMap { Self.intValue($0["code"]) } ?? -1
        if topCode != 0 || reqCode != 0 {
            let fallback = await fetchViaAndroidMusicu()
            if let vkey = fallback.vkey {
                vkeyCache[cacheKey] = (vkey, Date())
                log(.info, "QQ vkey 补取成功",
                    "songmid=\(songMid) 通道=Android-musicu \(fallback.detail ?? "") mediaMid=\(mediaMid != nil ? "有" : "无")")
                return vkey
            }
            let expired = Self.expiredSessionCodes.contains(topCode)
                || Self.expiredSessionCodes.contains(reqCode)
            return fail("topCode=\(topCode) reqCode=\(reqCode)\(expired ? "（会话过期码）" : "")；\(fallback.detail ?? "")",
                        transport: false)
        }
        guard let reqData = block?["data"] as? [String: Any],
              let infos = reqData["midurlinfo"] as? [[String: Any]] else {
            let fallback = await fetchViaAndroidMusicu()
            if let vkey = fallback.vkey {
                vkeyCache[cacheKey] = (vkey, Date())
                log(.info, "QQ vkey 补取成功",
                    "songmid=\(songMid) 通道=Android-musicu \(fallback.detail ?? "") mediaMid=\(mediaMid != nil ? "有" : "无")")
                return vkey
            }
            return fail("响应缺少 midurlinfo 键=\(block.map { Self.keyNames($0) } ?? "无 req_0")；\(fallback.detail ?? "")",
                        transport: false)
        }
        if let hit = extractVKey(from: infos) {
            vkeyCache[cacheKey] = (hit.vkey, Date())
            log(.info, "QQ vkey 补取成功",
                "songmid=\(songMid) 命中文件名序号=\(hit.index) mediaMid=\(mediaMid != nil ? "有" : "无")")
            return hit.vkey
        }
        let fallback = await fetchViaAndroidMusicu()
        if let vkey = fallback.vkey {
            vkeyCache[cacheKey] = (vkey, Date())
            log(.info, "QQ vkey 补取成功",
                "songmid=\(songMid) 通道=Android-musicu \(fallback.detail ?? "") mediaMid=\(mediaMid != nil ? "有" : "无")")
            return vkey
        }
        let results = infos.map { Self.intValue($0["result"]).map(String.init) ?? "无" }
            .joined(separator: ",")
        let echoed = Self.stringValue(reqData["uin"])
        let echoText = echoed == nil ? "无回显" : (echoed == "0" || echoed!.isEmpty ? "回显0（登录未被识别）" : "有回显")
        return fail("midurlinfo 无可用 vkey results=[\(results)] uin=\(echoText)；\(fallback.detail ?? "")",
                    transport: false)
    }

    private static let firefoxUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0"

    private static func gtk(_ key: String) -> Int {
        var hash = 5381
        for byte in key.utf8 {
            hash = (hash &* 33) &+ Int(byte)
        }
        return hash & 0x7fff_ffff
    }

    // MARK: - Statistics session

    private func ensureSession(cred: QQCredentials) async throws -> (uid: String, sid: String) {
        let defaults = UserDefaults.standard
        let savedUID = defaults.string(forKey: "qq.reportSessionUID") ?? ""
        let savedSID = defaults.string(forKey: "qq.reportSessionSID") ?? ""
        let savedDay = defaults.string(forKey: "qq.reportSessionDay") ?? ""
        if !savedUID.isEmpty, !savedSID.isEmpty, savedDay == Self.dailyDateKey() {
            return (savedUID, savedSID)
        }
        var comm = deviceComm()
        if !savedUID.isEmpty { comm["uid"] = savedUID }
        if !savedSID.isEmpty { comm["sid"] = savedSID }
        let payload: [String: Any] = [
            "comm": comm,
            "req_0": [
                "module": "music.getSession.session", "method": "GetSession",
                "param": ["uid": savedUID, "vkey": 0,
                          "caller": savedUID.isEmpty ? 2 : 1],
            ],
        ]
        let root = try await postMusicu(payload: payload, cred: nil)
        guard let block = root["req_0"] as? [String: Any],
              Self.intValue(block["code"]) == 0,
              let data = block["data"] as? [String: Any],
              let session = data["session"] as? [String: Any],
              let uid = Self.stringValue(session["uid"]), !uid.isEmpty,
              let sid = Self.stringValue(session["sid"]), !sid.isEmpty else {
            throw QQReportError(detail: "GetSession 未返回 uid/sid")
        }
        defaults.set(uid, forKey: "qq.reportSessionUID")
        defaults.set(sid, forKey: "qq.reportSessionSID")
        defaults.set(Self.dailyDateKey(), forKey: "qq.reportSessionDay")
        return (uid, sid)
    }

    // MARK: - musicu transport

    private func musicu(
        module: String, method: String, param: [String: Any], cred: QQCredentials
    ) async throws -> [String: Any] {
        var comm = deviceComm()
        comm["qq"] = cred.musicID
        comm["authst"] = cred.authst
        comm["tmeLoginType"] = cred.loginType
        let payload: [String: Any] = [
            "comm": comm,
            "req_0": ["module": module, "method": method, "param": param],
        ]
        let root = try await postMusicu(payload: payload, cred: cred)
        if let code = Self.intValue(root["code"]), code != 0 {
            throw QQReportError(code: code, detail: "\(method) 顶层 code=\(code)")
        }
        guard let block = root["req_0"] as? [String: Any] else {
            throw QQReportError(detail: "\(method) 响应缺少 req_0")
        }
        if let code = Self.intValue(block["code"]), code != 0 {
            throw QQReportError(code: code, detail: "\(method) code=\(code)")
        }
        if let subcode = Self.intValue(block["subcode"]), subcode != 0 {
            throw QQReportError(code: subcode, detail: "\(method) subcode=\(subcode)")
        }
        guard let data = block["data"] as? [String: Any] else {
            throw QQReportError(detail: "\(method) 响应 data 形态不识别")
        }
        return data
    }

    /// musicu with one expired-session recovery
    /// (fix266): an expired code forces a real plugin
    /// renewal and retries once with the fresh
    /// credential; when renewal does not land, the
    /// original expired error is rethrown so callers
    /// can queue / name the failure instead of
    /// mistaking it for success.
    private func musicuRefreshing(
        module: String, method: String, param: [String: Any], cred: QQCredentials
    ) async throws -> [String: Any] {
        do {
            return try await musicu(module: module, method: method, param: param, cred: cred)
        } catch let error as QQReportError {
            guard let code = error.code,
                  Self.expiredSessionCodes.contains(code),
                  let refreshed = await credentials(forceRefresh: true) else {
                throw error
            }
            log(.info, "QQ 会话过期已刷新重试",
                "\(method) code=\(code)，强制刷新后重试一次")
            return try await musicu(
                module: module, method: method, param: param, cred: refreshed)
        }
    }

    private func postMusicu(payload: [String: Any], cred: QQCredentials?) async throws -> [String: Any] {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw QQReportError(detail: "musicu 地址不可用")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.androidUserAgent, forHTTPHeaderField: "User-Agent")
        if let cred {
            request.setValue(cred.cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // fix222 面 C：musicu 通用通道归 other 桶
            // （读侧与上报辅助共用此通道，无法在通道
            // 层区分上报本体，见 NOTES-C 待补项）。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0,
                bytesOut: Int64(request.httpBody?.count ?? 0),
                failed: !Task.isCancelled)
            if Task.isCancelled { throw CancellationError() }
            throw QQReportError(detail: "网络请求失败")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other, bytesIn: Int64(data.count),
            bytesOut: Int64(request.httpBody?.count ?? 0),
            failed: status != 200)
        guard status == 200 else {
            throw QQReportError(detail: "HTTP \(status)")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw QQReportError(detail: "响应不是 JSON 对象")
        }
        return root
    }

    // MARK: - Credentials and device profile

    private struct QQCredentials {
        let musicID: String
        let authst: String
        /// vkey-path login key (plugin loginKeyOf order:
        /// qm_keyst first) — distinct from the collection
        /// authst order above.
        let loginKey: String
        /// g_tk source key (plugin gtkOf order:
        /// qqmusic_key first).
        let gtkKey: String
        let loginType: Int
        let encryptedID: String
        let cookieHeader: String
    }

    /// Force one credential renewal pass before a retry
    /// (fix185): `freshCookie` runs the plugin's
    /// `auth@1.refreshSession` through `prepareSession`,
    /// so the `credentials()` re-read after this call
    /// sees the renewed session instead of the rejected
    /// one. The call sites in `latestComments` and
    /// `hotComments` (fix184) named this helper before
    /// it existed; the renewal itself is the same one
    /// `credentials()` performs on every read.
    private func refreshCredentialsForReport() async {
        _ = await QQMusicSessionStore.shared.forceFreshCookie()
    }

    /// Credential read; `forceRefresh` first forces one
    /// real plugin renewal (fix266) — used after an
    /// expired-session code, where re-reading the same
    /// cookie only retries with the rejected authst.
    /// Returns nil when a forced renewal did not land
    /// fresh credentials, so callers queue instead of
    /// sending into a dead session.
    private func credentials(forceRefresh: Bool = false) async -> QQCredentials? {
        let cookie: String?
        if forceRefresh {
            let forced = await QQMusicSessionStore.shared.forceFreshCookie()
            guard forced.renewed else {
                log(.warning, "QQ 会话强制刷新失败",
                    "插件 refreshSession 未换新凭证（无刷新能力或刷新被拒），本段不照发")
                return nil
            }
            log(.info, "QQ 会话已强制刷新", "过期码后插件已换新凭证")
            renewalLandedInCurrentSegment = true
            cookie = forced.cookie
        } else {
            cookie = await QQMusicSessionStore.shared.freshCookie()
        }
        guard let cookie, !cookie.isEmpty else { return nil }
        var fields: [String: String] = [:]
        for pair in cookie.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            fields[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                parts[1].trimmingCharacters(in: .whitespaces)
        }
        func usableID(_ raw: String?) -> String? {
            guard var value = raw?.trimmingCharacters(in: .whitespaces), !value.isEmpty else {
                return nil
            }
            if value.hasPrefix("o"), value.dropFirst().allSatisfy(\.isNumber) {
                value = String(value.dropFirst())
            }
            guard value.allSatisfy(\.isNumber) else { return nil }
            let stripped = value.drop(while: { $0 == "0" })
            return stripped.isEmpty ? nil : String(stripped)
        }
        var musicID: String?
        for key in ["str_musicid", "qqmusic_uin", "uin", "wxuin", "pt2gguin", "p_uin", "loginuin"] {
            if let candidate = usableID(fields[key]) {
                musicID = candidate
                break
            }
        }
        var authst: String?
        for key in ["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"] {
            if let value = fields[key], !value.isEmpty {
                authst = value
                break
            }
        }
        guard let musicID, let authst else { return nil }
        var loginKey = authst
        for key in ["qm_keyst", "qqmusic_key", "music_key", "wxskey", "musickey", "p_skey"] {
            if let value = fields[key], !value.isEmpty {
                loginKey = value
                break
            }
        }
        var gtkKey = ""
        for key in ["qqmusic_key", "qm_keyst", "wxskey", "p_skey", "skey"] {
            if let value = fields[key], !value.isEmpty {
                gtkKey = value
                break
            }
        }
        let isWeChat = usableID(fields["wxuin"]) != nil
            || !(fields["wxopenid"] ?? "").isEmpty
        let loginType = fields["music_login_type"].flatMap(Int.init)
            ?? fields["tmelogintype"].flatMap(Int.init)
            ?? (isWeChat ? 1 : 2)
        // EncryptedUin discovered by an earlier homepage
        // read persists (fix173): relation lists need it
        // as HostUin and the cookie often lacks it.
        let encryptedID = fields["encryptuin"] ?? fields["encrypt_uin"] ?? fields["euin"]
            ?? UserDefaults.standard.string(forKey: "qq.encryptedUin") ?? ""
        let order = ["uin", "wxuin", "p_uin", "wxopenid", "qm_keyst", "qqmusic_key",
                     "music_key", "wxskey", "wx_skey", "musickey", "p_skey", "skey",
                     "pt4_token", "str_musicid"]
        var pairs = order.compactMap { key in fields[key].map { "\(key)=\($0)" } }
        if usableID(fields["uin"]) == nil, let wxuin = fields["wxuin"], !wxuin.isEmpty {
            pairs.insert("uin=\(wxuin)", at: 0)
        }
        pairs.append("tmeLoginType=\(loginType)")
        return QQCredentials(
            musicID: musicID, authst: authst, loginKey: loginKey, gtkKey: gtkKey,
            loginType: loginType,
            encryptedID: encryptedID, cookieHeader: pairs.joined(separator: "; "))
    }

    private static let androidUserAgent = "QQMusic 14090008(android 10)"

    private func deviceFields() -> [(String, String)] {
        let defaults = UserDefaults.standard
        return [
            ("ct", "11"), ("cv", "14090008"), ("v", "14090008"),
            ("chid", "10003505"), ("tmeAppID", "qqmusic"),
            ("QIMEI", defaults.string(forKey: "qq.deviceQIMEI") ?? ""),
            ("QIMEI36", defaults.string(forKey: "qq.deviceQIMEI36") ?? ""),
            ("OpenUDID", openUDID()), ("udid", openUDID()),
            ("OpenUDID2", openUDID()), ("aid", androidID()),
            ("os_ver", "10"), ("phonetype", "MI 6"),
            ("devicelevel", "29"), ("newdevicelevel", "29"),
            ("rom", romFingerprint()),
        ]
    }

    private func deviceComm() -> [String: Any] {
        let defaults = UserDefaults.standard
        var comm: [String: Any] = [
            "ct": 11, "cv": 14090008, "v": 14090008,
            "chid": "10003505", "tmeAppID": "qqmusic",
            "QIMEI": defaults.string(forKey: "qq.deviceQIMEI") ?? "",
            "QIMEI36": defaults.string(forKey: "qq.deviceQIMEI36") ?? "",
            "OpenUDID": openUDID(), "udid": openUDID(),
            "OpenUDID2": openUDID(), "aid": androidID(),
            "os_ver": "10", "phonetype": "MI 6",
            "devicelevel": "29", "newdevicelevel": "29",
            "rom": romFingerprint(),
        ]
        if let uid = defaults.string(forKey: "qq.reportSessionUID"), !uid.isEmpty {
            comm["uid"] = uid
        }
        if let sid = defaults.string(forKey: "qq.reportSessionSID"), !sid.isEmpty {
            comm["sid"] = sid
        }
        return comm
    }

    private func openUDID() -> String {
        persisted("qq.reportOpenUDID") {
            UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        }
    }

    private func androidID() -> String {
        persisted("qq.reportAndroidID") { Self.randomHex(16) }
    }

    private func deviceGUID() -> String {
        persisted("qq.reportGUID") { String(Int.random(in: 100_000_000...999_999_999)) }
    }

    private func romFingerprint() -> String {
        persisted("qq.reportROM") {
            "xiaomi/iarim/sagit:10/eomam.200122.001/\(Int.random(in: 1_000_000...9_999_999)):user/release-keys"
        }
    }

    private func persisted(_ key: String, make: () -> String) -> String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let value = make()
        defaults.set(value, forKey: key)
        return value
    }

    private static func randomHex(_ count: Int) -> String {
        let digits: [Character] = Array("0123456789abcdef")
        return String((0..<count).map { _ in digits.randomElement() ?? "0" })
    }

    // MARK: - Daily ledger and id cache

    private static let dailyLimitSeconds = 24 * 3_600

    private func dailyReportedSeconds() -> Int {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "qq.reportDailyDate") == Self.dailyDateKey() else {
            return 0
        }
        return defaults.integer(forKey: "qq.reportDailySeconds")
    }

    private func addDailyReportedSeconds(_ seconds: Int) {
        let defaults = UserDefaults.standard
        // 先读后写（fix170 复核 S3）：日期不符时
        // dailyReportedSeconds() 返回 0，避免昨日秒
        // 数结转进今日台账提前误触 24h 上限。
        let current = dailyReportedSeconds()
        defaults.set(Self.dailyDateKey(), forKey: "qq.reportDailyDate")
        defaults.set(current + seconds, forKey: "qq.reportDailySeconds")
        let total = defaults.integer(forKey: "qq.reportTotalSeconds")
        defaults.set(total + seconds, forKey: "qq.reportTotalSeconds")
        let tracks = defaults.integer(forKey: "qq.reportTrackCount")
        defaults.set(tracks + 1, forKey: "qq.reportTrackCount")
        defaults.set(Date().timeIntervalSince1970, forKey: "qq.reportLastSyncedAt")
    }

    struct SyncSnapshot: Sendable {
        let todaySeconds: Int
        let totalSeconds: Int
        let trackCount: Int
        let lastSyncedAt: Date?
    }

    func currentSyncSnapshot() -> SyncSnapshot {
        let defaults = UserDefaults.standard
        let lastTS = defaults.double(forKey: "qq.reportLastSyncedAt")
        return SyncSnapshot(
            todaySeconds: dailyReportedSeconds(),
            totalSeconds: defaults.integer(forKey: "qq.reportTotalSeconds"),
            trackCount: defaults.integer(forKey: "qq.reportTrackCount"),
            lastSyncedAt: lastTS > 0 ? Date(timeIntervalSince1970: lastTS) : nil
        )
    }

    private static func dailyDateKey() -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day], from: Date())
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private func cachedNumericID(songMid: String) -> Int? {
        let map = UserDefaults.standard.dictionary(forKey: "qq.reportSongIDs") ?? [:]
        return (map[songMid] as? NSNumber)?.intValue
    }

    private func cacheNumericID(_ numericID: Int, songMid: String) {
        let defaults = UserDefaults.standard
        var map = defaults.dictionary(forKey: "qq.reportSongIDs") ?? [:]
        map[songMid] = numericID
        if map.count > 200 {
            map = Dictionary(uniqueKeysWithValues: Array(map.prefix(200)))
        }
        defaults.set(map, forKey: "qq.reportSongIDs")
    }

    // MARK: - Parsing helpers

    private struct QQReportError: Error {
        var code: Int?
        let detail: String
    }

    private func describe(_ error: Error) -> String {
        if let reportError = error as? QQReportError {
            return reportError.detail
        }
        return "请求失败"
    }

    private func log(_ level: DiagnosticLogStore.Level, _ message: String, _ detail: String) {
        DiagnosticLogStore.shared.append(
            level: level, category: "QQ 时长", message: message,
            detail: detail, runCategory: .network)
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string.trimmingCharacters(in: .whitespaces))
        default:
            return nil
        }
    }

    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private static func normalizedKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Keys are tried in priority order (fix170 复核
    /// S12): the first key with a numeric hit anywhere
    /// in the tree wins, so same-level multi-key hits
    /// never depend on dictionary iteration order.
    private static func findCount(in value: Any, keys: [String]) -> Int? {
        for key in keys {
            if let found = findValue(in: value, wanted: normalizedKey(key)),
               let count = intValue(found.value) {
                return count
            }
        }
        return nil
    }

    private static func findDuration(in value: Any, keys: [String]) -> Int? {
        for key in keys {
            guard let found = findValue(in: value, wanted: normalizedKey(key)),
                  let raw = intValue(found.value) else { continue }
            if found.key.contains("minute") { return raw * 60 }
            if found.key.contains("millisecond") || found.key.hasSuffix("ms") {
                return raw / 1_000
            }
            return raw
        }
        return nil
    }

    private static func findValue(
        in value: Any, wanted: String
    ) -> (key: String, value: Any)? {
        if let dict = value as? [String: Any] {
            for (key, child) in dict {
                let normalized = normalizedKey(key)
                if normalized == wanted, intValue(child) != nil {
                    return (normalized, child)
                }
            }
            for child in dict.values {
                if let found = findValue(in: child, wanted: wanted) {
                    return found
                }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = findValue(in: child, wanted: wanted) {
                    return found
                }
            }
        }
        return nil
    }

    private static func collectStrings(_ value: Any, into strings: inout [String]) {
        if let string = value as? String {
            strings.append(string)
        } else if let dict = value as? [String: Any] {
            for child in dict.values { collectStrings(child, into: &strings) }
        } else if let array = value as? [Any] {
            for child in array { collectStrings(child, into: &strings) }
        }
    }

    // MARK: - QQ comments (fix173, host read)

    /// One QQ comment with its floor replies （楼中楼）.
    /// `id` is the raw CmId (fix184): the write endpoints
    /// take it verbatim, and the hot/latest segments
    /// share one CmId namespace, so praise state stays
    /// linked across segments. `rootCmID` is the floor
    /// owner's CmId (== cmID for a top-level comment).
    struct QQCommentEntry: Sendable, Identifiable {
        var id: String
        var rootCmID: String
        var content: String
        var time: Date?
        var likedCount: Int
        var nickname: String
        var avatarURL: String?
        var location: String?
        var replies: [QQCommentEntry]
        var isPraised: Bool = false
        var isSelf: Bool = false
        var authorEncryptUIN: String? = nil
        var replyCount: Int = 0
    }

    struct QQCommentPage: Sendable {
        var entries: [QQCommentEntry]
        var total: Int
        var hasMore: Bool
        /// Server row count before local filtering, so
        /// paging advances by what the server sent even
        /// when some rows are dropped (fix184 S10).
        var rawCount: Int = 0
    }

    /// Numeric QQ song id for comment endpoints: metadata
    /// first, then the reporter's cached detail lookup.
    func numericSongID(songMid: String, knownID: Int?) async -> Int? {
        if let knownID, knownID > 0 { return knownID }
        if let cached = cachedNumericID(songMid: songMid) { return cached }
        guard let cred = await credentials() else { return nil }
        await ensureDeviceBootstrap()
        let probe = QQReportSong(
            songMid: songMid, numericID: nil, title: "",
            artistNames: [], durationMS: 0)
        return (try? await resolveIdentity(song: probe, cred: cred))?.numericID
    }

    /// Latest comments through the official H5 comment
    /// endpoint (cmd=8), paged by page number. This is
    /// the pre-stage-4 host behaviour restored: the QQ
    /// plugin merges hot+latest into one list and caps
    /// its page size at 25 while advancing pages by the
    /// host's limit, which made both tabs identical and
    /// paging skip entries.
    func latestComments(songID: Int, page: Int, pageSize: Int) async throws -> QQCommentPage {
        // Logged-in reads carry the session (fix184) so
        // ispraise / enable_delete reflect this account;
        // anonymous reads keep the exact pre-fix184
        // shape. An expired session must never make
        // reads worse than anonymous (fix184 review
        // L3): auth rejections refresh once, then fall
        // back to the anonymous read.
        var cred = await credentials()
        var root = try await latestRoot(songID: songID, page: page, pageSize: pageSize, cred: cred)
        if cred != nil, Self.qqAuthCodes.contains(Self.intValue(root["code"]) ?? -1) {
            logRead("QQ 最新评论登录态失效", "刷新凭证重试")
            await refreshCredentialsForReport()
            cred = await credentials()
            root = try await latestRoot(songID: songID, page: page, pageSize: pageSize, cred: cred)
            if cred != nil, Self.qqAuthCodes.contains(Self.intValue(root["code"]) ?? -1) {
                logRead("QQ 最新评论登录态仍失效", "回退匿名读取")
                root = try await latestRoot(songID: songID, page: page, pageSize: pageSize, cred: nil)
            }
        }
        guard Self.intValue(root["code"]) == 0,
              let comment = root["comment"] as? [String: Any] else {
            throw QQHostMusicuError(
                code: Self.intValue(root["code"]),
                detail: "QQ 评论读取失败")
        }
        let rows = (comment["commentlist"] as? [[String: Any]]) ?? []
        let total = Self.intValue(comment["commenttotal"]) ?? 0
        let entries = rows.compactMap { Self.latestCommentEntry($0) }
        logRead("QQ 最新评论", "页=\(page) 条数=\(entries.count) 总数=\(total)")
        return QQCommentPage(
            entries: entries, total: total,
            hasMore: (page + 1) * pageSize < total,
            rawCount: rows.count)
    }

    private func latestRoot(
        songID: Int, page: Int, pageSize: Int, cred: QQCredentials?
    ) async throws -> [String: Any] {
        guard let url = URL(string: "https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg") else {
            throw QQHostMusicuError(code: nil, detail: "QQ 评论地址不可用")
        }
        var fields: [(String, String)] = [
            ("uin", "0"), ("format", "json"), ("cid", "205360772"),
            ("reqtype", "2"), ("biztype", "1"), ("topid", String(songID)),
            ("cmd", "8"), ("needmusiccrit", "1"),
            ("pagenum", String(max(0, page))), ("pagesize", String(pageSize)),
        ]
        if let cred {
            fields.append(("loginUin", cred.musicID))
            fields.append(("g_tk", String(Self.gtk(cred.gtkKey))))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        if let cred {
            request.setValue(cred.cookieHeader, forHTTPHeaderField: "Cookie")
        }
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "Mozilla/5.0 (compatible; MSIE 9.0; Windows NT 6.1; WOW64; Trident/5.0)",
            forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(fields.map { "\($0.0)=\($0.1)" }.joined(separator: "&").utf8)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            // fix222 面 C：QQ 评论宿主直连归 other 桶。
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0,
                bytesOut: Int64(request.httpBody?.count ?? 0),
                failed: !Task.isCancelled)
            if Task.isCancelled { throw CancellationError() }
            throw QQHostMusicuError(code: nil, detail: "QQ 评论请求失败")
        }
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other, bytesIn: Int64(data.count),
            bytesOut: Int64(request.httpBody?.count ?? 0),
            failed: (response as? HTTPURLResponse)?.statusCode != 200)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw QQHostMusicuError(code: nil, detail: "QQ 评论读取失败")
        }
        return root
    }

    /// Hot comments through the official musicu
    /// GetHotCommentList (the pre-stage-4 host route),
    /// paged by page number with floor replies inline.
    func hotComments(songID: Int, page: Int, pageSize: Int) async throws -> QQCommentPage {
        // Logged-in hot reads go through the host Android
        // musicu channel (fix184) so IsPraised / IsSelf
        // reflect this account; anonymous reads keep the
        // Web-comm shape below unchanged. An expired
        // session must never make reads worse than the
        // anonymous route (fix184 review L3): auth
        // rejections refresh once, then fall back to the
        // anonymous read below.
        if let cred = await credentials() {
            await ensureDeviceBootstrap()
            let param: [String: Any] = [
                "BizType": 1, "BizId": String(songID),
                "LastCommentSeqNo": "", "PageSize": pageSize,
                "PageNum": max(0, page), "HotType": 1,
                "WithAirborne": 0, "PicEnable": 1,
            ]
            do {
                let data = try await musicu(
                    module: "music.globalComment.CommentRead",
                    method: "GetHotCommentList", param: param, cred: cred)
                return try Self.hotPage(from: data, page: page, pageSize: pageSize)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as QQReportError
                where Self.qqAuthCodes.contains(error.code ?? -1) {
                logRead("QQ 热门评论登录态失效", "刷新凭证重试")
                await refreshCredentialsForReport()
                if let refreshed = await credentials() {
                    do {
                        let data = try await musicu(
                            module: "music.globalComment.CommentRead",
                            method: "GetHotCommentList", param: param, cred: refreshed)
                        return try Self.hotPage(from: data, page: page, pageSize: pageSize)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let retryError as QQReportError
                        where Self.qqAuthCodes.contains(retryError.code ?? -1) {
                        logRead("QQ 热门评论登录态仍失效", "回退匿名读取")
                    }
                }
            }
        }
        let payload: [String: Any] = [
            "comm": [
                "cv": 4747474, "ct": 24, "format": "json",
                "inCharset": "utf-8", "outCharset": "utf-8",
                "notice": 0, "platform": "yqq.json",
                "needNewCode": 1, "uin": 0,
            ],
            "req": [
                "module": "music.globalComment.CommentRead",
                "method": "GetHotCommentList",
                "param": [
                    "BizType": 1, "BizId": String(songID),
                    "LastCommentSeqNo": "", "PageSize": pageSize,
                    "PageNum": max(0, page), "HotType": 1,
                    "WithAirborne": 0, "PicEnable": 1,
                ],
            ],
        ]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw QQHostMusicuError(code: nil, detail: "QQ 评论地址不可用")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/113.0.0.0 Safari/537.36 Edg/113.0.0.0",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other, bytesIn: 0,
                bytesOut: Int64(request.httpBody?.count ?? 0),
                failed: !Task.isCancelled)
            if Task.isCancelled { throw CancellationError() }
            throw QQHostMusicuError(code: nil, detail: "QQ 热门评论请求失败")
        }
        BatteryUsageStore.shared.recordNetwork(
            bucket: .other, bytesIn: Int64(data.count),
            bytesOut: Int64(request.httpBody?.count ?? 0),
            failed: (response as? HTTPURLResponse)?.statusCode != 200)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Self.intValue(root["code"]) == 0,
              let block = root["req"] as? [String: Any],
              Self.intValue(block["code"]) == 0,
              let blockData = block["data"] as? [String: Any],
              let list = blockData["CommentList"] as? [String: Any] else {
            throw QQHostMusicuError(code: nil, detail: "QQ 热门评论读取失败")
        }
        let rows = (list["Comments"] as? [[String: Any]]) ?? []
        let total = Self.intValue(list["Total"]) ?? 0
        let entries = rows.compactMap { Self.hotCommentEntry($0) }
        logRead("QQ 热门评论", "页=\(page) 条数=\(entries.count) 总数=\(total)")
        return QQCommentPage(
            entries: entries, total: total,
            hasMore: (page + 1) * pageSize < total,
            rawCount: rows.count)
    }

    // MARK: - QQ comments (fix184, host write)

    struct QQCommentPostResult: Sendable {
        var addedCmID: String
        var parentCmID: String?
        var floor: Int?
    }

    enum QQCommentWriteError: Error, LocalizedError {
        case notLoggedIn
        /// code=10009: the comment was recorded but needs
        /// a security verification before it shows.
        case verifyRequired(url: String, addedCmID: String?)
        /// Server rejected with a business code; message
        /// is the server Msg when present.
        case rejected(code: Int, message: String?)
        /// Transport failed after the request may have
        /// landed: never resend, refresh to reconcile.
        case uncertain(String)

        var errorDescription: String? {
            switch self {
            case .notLoggedIn:
                return "QQ 音乐登录已过期"
            case .verifyRequired:
                return "评论需要完成安全验证"
            case .rejected(_, let message):
                return message ?? "评论操作被拒绝"
            case .uncertain(let detail):
                return detail
            }
        }
    }

    /// Whether a QQ session usable for comment writes
    /// is present (same predicate as the write path).
    func hasQQCommentSession() async -> Bool {
        await credentials() != nil
    }

    /// Auth-rejection class shared by the read fallback
    /// and the write replay (1000 = not logged in /
    /// expired session on the QQ musicu channels).
    private static let qqAuthCodes: Set<Int> = [1000, 4000, 104400, 104401]

    private static func hotPage(
        from data: [String: Any], page: Int, pageSize: Int
    ) throws -> QQCommentPage {
        guard let list = data["CommentList"] as? [String: Any] else {
            throw QQHostMusicuError(code: nil, detail: "QQ 热门评论读取失败")
        }
        let rows = (list["Comments"] as? [[String: Any]]) ?? []
        let total = intValue(list["Total"]) ?? 0
        let entries = rows.compactMap { hotCommentEntry($0) }
        return QQCommentPage(
            entries: entries, total: total,
            hasMore: (page + 1) * pageSize < total,
            rawCount: rows.count)
    }

    /// Post a comment; `replyingToCmID` (a raw CmId of
    /// the comment being replied to) makes it a reply.
    /// Single submission: the only replay is after a
    /// clear auth rejection (code 1000 class), where the
    /// server states the write did not execute.
    func postQQComment(
        songID: Int, content: String, replyingToCmID: String?
    ) async throws -> QQCommentPostResult {
        guard let cred = await credentials() else {
            throw QQCommentWriteError.notLoggedIn
        }
        await ensureDeviceBootstrap()
        var param: [String: Any] = [
            "Content": content, "BizType": 1,
            "BizId": String(songID), "BizSubType": 2,
        ]
        if let replyingToCmID, !replyingToCmID.isEmpty {
            param["RepliedCmId"] = replyingToCmID
        }
        let raw = try await musicuWrite(
            module: "music.globalComment.CommentWriteServer",
            method: "AddComment", param: param, cred: cred)
        if raw.codes.contains(10009) {
            let url = Self.stringValue(raw.data["VerifyUrl"]) ?? ""
            logRead("QQ 发表评论被风控拦截", "层码=\(raw.codes) 验证页=\(url.isEmpty ? "无" : "有")")
            throw QQCommentWriteError.verifyRequired(
                url: url,
                addedCmID: Self.stringValue(raw.data["AddedCmId"]))
        }
        let added = Self.stringValue(raw.data["AddedCmId"]) ?? ""
        guard raw.codes.allSatisfy({ $0 == 0 }), !added.isEmpty else {
            logRead("QQ 发表评论失败", "层码=\(raw.codes)")
            throw QQCommentWriteError.rejected(
                code: raw.codes.first(where: { $0 != 0 }) ?? -1,
                message: Self.stringValue(raw.data["Msg"]))
        }
        logRead("QQ 发表评论成功", "回复=\(replyingToCmID == nil ? "否" : "是")")
        return QQCommentPostResult(
            addedCmID: added,
            parentCmID: Self.stringValue(raw.data["ParentCmId"]),
            floor: Self.intValue((raw.data["Floor"] as? [String: Any])?["Num"]))
    }

    /// Praise (true) or unpraise (false) a comment by
    /// raw CmId. Set-state semantics, idempotent.
    func setQQCommentPraised(cmID: String, praised: Bool) async throws {
        guard let cred = await credentials() else {
            throw QQCommentWriteError.notLoggedIn
        }
        await ensureDeviceBootstrap()
        let raw = try await musicuWrite(
            module: "music.globalComment.CommentWrite",
            method: "PraiseComment",
            param: [
                "new_": praised ? 1 : 0, "CmId": cmID,
                "Type": 1, "IMEI": "", "Ext": "",
            ],
            cred: cred)
        guard raw.codes.allSatisfy({ $0 == 0 }) else {
            logRead("QQ 评论点赞失败", "层码=\(raw.codes)")
            throw QQCommentWriteError.rejected(
                code: raw.codes.first(where: { $0 != 0 }) ?? -1,
                message: Self.stringValue(raw.data["Msg"]))
        }
        logRead("QQ 评论点赞成功", "状态=\(praised ? "赞" : "取消")")
    }

    /// Delete an own comment by raw CmId; a missing
    /// comment also answers success server-side.
    func deleteQQComment(cmID: String) async throws {
        guard let cred = await credentials() else {
            throw QQCommentWriteError.notLoggedIn
        }
        await ensureDeviceBootstrap()
        let raw = try await musicuWrite(
            module: "music.globalComment.CommentWriteServer",
            method: "DelComment",
            param: ["CommentId": cmID],
            cred: cred)
        guard raw.codes.allSatisfy({ $0 == 0 }) else {
            logRead("QQ 删除评论失败", "层码=\(raw.codes)")
            throw QQCommentWriteError.rejected(
                code: raw.codes.first(where: { $0 != 0 }) ?? -1,
                message: Self.stringValue(raw.data["Msg"]))
        }
        logRead("QQ 删除评论成功", "CmId 已删除")
    }

    /// Write-path transport: returns every code layer
    /// (top / req_0.code / block subcode / data.code /
    /// data.SubCode) instead of throwing on business
    /// codes, because 10009 carries its VerifyUrl
    /// inside data and business codes may sit on any
    /// layer (fix184 review L2). The single replay
    /// covers the auth-rejection class (1000 / host
    /// expiry set) after a credential refresh;
    /// transport failures surface as `.uncertain` and
    /// are never resent.
    private func musicuWrite(
        module: String, method: String,
        param: [String: Any], cred: QQCredentials
    ) async throws -> (codes: [Int], data: [String: Any]) {
        @MainActor
        func attempt(_ activeCred: QQCredentials) async throws -> (codes: [Int], data: [String: Any]) {
            var comm = deviceComm()
            comm["qq"] = activeCred.musicID
            comm["authst"] = activeCred.authst
            comm["tmeLoginType"] = activeCred.loginType
            let payload: [String: Any] = [
                "comm": comm,
                "req_0": ["module": module, "method": method, "param": param],
            ]
            let root: [String: Any]
            do {
                root = try await postMusicu(payload: payload, cred: activeCred)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw QQCommentWriteError.uncertain("网络请求失败，请刷新评论确认结果")
            }
            let block = root["req_0"] as? [String: Any] ?? [:]
            let data = block["data"] as? [String: Any] ?? [:]
            // A missing layer stays out of the list (an
            // absent data layer is normal for praise);
            // a present-but-unparseable layer counts -1.
            var codes: [Int] = [Self.intValue(root["code"]) ?? -1]
            codes.append(Self.intValue(block["code"]) ?? -1)
            if block["subcode"] != nil {
                codes.append(Self.intValue(block["subcode"]) ?? -1)
            }
            if data["code"] != nil {
                codes.append(Self.intValue(data["code"]) ?? -1)
            }
            if data["SubCode"] != nil {
                codes.append(Self.intValue(data["SubCode"]) ?? -1)
            }
            return (codes, data)
        }
        var result = try await attempt(cred)
        let authCodes: Set<Int> = [1000, 4000, 104400, 104401]
        if result.codes.contains(where: authCodes.contains) {
            // The server refused before executing: refresh
            // the session once and replay exactly once.
            await ensureDeviceBootstrap()
            if let refreshed = await credentials() {
                result = try await attempt(refreshed)
            }
            if result.codes.contains(where: authCodes.contains) {
                throw QQCommentWriteError.notLoggedIn
            }
        }
        return result
    }

    private static func latestCommentEntry(_ row: [String: Any]) -> QQCommentEntry? {
        // `rootcommentid` is the floor owner's CmId;
        // `commentid` is the floor's newest comment id
        // (== rootcommentid only when there are no
        // replies), so write targets must use the root
        // and sub ids, never `commentid` (fix184).
        let rootID = stringValue(row["rootcommentid"]) ?? ""
        var content = decodeCommentEmoji(stringValue(row["rootcommentcontent"]) ?? "")
        content = content.replacingOccurrences(of: "\\n", with: "\n")
        guard !content.isEmpty, !rootID.isEmpty else { return nil }
        var nickname = stringValue(row["rootcommentnick"]) ?? stringValue(row["nick"]) ?? ""
        if nickname.hasPrefix("@") { nickname = String(nickname.dropFirst()) }
        var avatar = stringValue(row["avatarurl"])
        var liked = intValue(row["praisenum"]) ?? 0
        var praised = (intValue(row["ispraise"]) ?? 0) != 0
        var replies: [QQCommentEntry] = []
        if let middles = row["middlecommentcontent"] as? [[String: Any]], !middles.isEmpty {
            // The H5 payload puts the floor owner's avatar
            // and praise on the first middle row; move them
            // back to the root and read the floor in order.
            var ordered = middles
            if var first = ordered.first {
                avatar = stringValue(first["avatarurl"]) ?? avatar
                liked = intValue(first["praisenum"]) ?? liked
                praised = praised || (intValue(first["ispraise"]) ?? 0) != 0
                first["avatarurl"] = nil
                ordered[0] = first
            }
            replies = ordered.reversed().compactMap { sub in
                let text = decodeCommentEmoji(stringValue(sub["subcommentcontent"]) ?? "")
                    .replacingOccurrences(of: "\\n", with: "\n")
                let subID = stringValue(sub["subcommentid"]) ?? ""
                guard !text.isEmpty, !subID.isEmpty else { return nil }
                var subNick = stringValue(sub["replynick"]) ?? ""
                if subNick.hasPrefix("@") { subNick = String(subNick.dropFirst()) }
                return QQCommentEntry(
                    id: subID, rootCmID: rootID,
                    content: text, time: nil,
                    likedCount: intValue(sub["praisenum"]) ?? 0,
                    nickname: subNick,
                    avatarURL: stringValue(sub["avatarurl"]),
                    location: nil, replies: [],
                    isPraised: (intValue(sub["ispraise"]) ?? 0) != 0,
                    isSelf: (intValue(sub["enable_delete"]) ?? 0) != 0,
                    authorEncryptUIN: stringValue(sub["encrypt_replyuin"]))
            }
        }
        let seconds = intValue(row["time"]) ?? 0
        return QQCommentEntry(
            id: rootID, rootCmID: rootID, content: content,
            time: seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil,
            likedCount: liked, nickname: nickname,
            avatarURL: avatar, location: nil, replies: replies,
            isPraised: praised,
            // Root ownership trusts root_enable_delete
            // only: the plain enable_delete may describe
            // the floor's newest reply instead (S8).
            isSelf: (intValue(row["root_enable_delete"]) ?? 0) != 0,
            authorEncryptUIN: stringValue(row["encrypt_rootcommentuin"]),
            replyCount: replies.count)
    }

    private static func hotCommentEntry(_ row: [String: Any]) -> QQCommentEntry? {
        let content = decodeCommentEmoji(stringValue(row["Content"]) ?? "")
            .replacingOccurrences(of: "\\n", with: "\n")
        let cmID = stringValue(row["CmId"]) ?? ""
        guard !content.isEmpty, !cmID.isEmpty else { return nil }
        let seconds = intValue(row["PubTime"]) ?? 0
        let replies = ((row["SubComments"] as? [[String: Any]]) ?? []).compactMap { sub -> QQCommentEntry? in
            let text = decodeCommentEmoji(stringValue(sub["Content"]) ?? "")
                .replacingOccurrences(of: "\\n", with: "\n")
            let subCmID = stringValue(sub["CmId"]) ?? ""
            guard !text.isEmpty, !subCmID.isEmpty else { return nil }
            let subSeconds = intValue(sub["PubTime"]) ?? 0
            return QQCommentEntry(
                id: subCmID, rootCmID: cmID,
                content: text,
                time: subSeconds > 0 ? Date(timeIntervalSince1970: TimeInterval(subSeconds)) : nil,
                likedCount: intValue(sub["PraiseNum"]) ?? 0,
                nickname: stringValue(sub["Nick"]) ?? "",
                avatarURL: stringValue(sub["Avatar"]),
                location: stringValue(sub["Location"]) ?? stringValue(row["Location"]),
                replies: [],
                isPraised: (intValue(sub["IsPraised"]) ?? 0) != 0,
                isSelf: (intValue(sub["IsSelf"]) ?? 0) != 0,
                authorEncryptUIN: stringValue(sub["EncryptUin"]))
        }
        return QQCommentEntry(
            id: cmID, rootCmID: cmID, content: content,
            time: seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil,
            likedCount: intValue(row["PraiseNum"]) ?? 0,
            nickname: stringValue(row["Nick"]) ?? "",
            avatarURL: stringValue(row["Avatar"]),
            location: stringValue(row["Location"]), replies: replies,
            isPraised: (intValue(row["IsPraised"]) ?? 0) != 0,
            isSelf: (intValue(row["IsSelf"]) ?? 0) != 0,
            authorEncryptUIN: stringValue(row["EncryptUin"]),
            replyCount: intValue(row["ReplyCnt"]) ?? replies.count)
    }

    private static func decodeCommentEmoji(_ raw: String) -> String {
        var result = raw
        guard result.contains("[em]") else { return result }
        for (code, emoji) in commentEmojis {
            result = result.replacingOccurrences(of: "[em]\(code)[/em]", with: emoji)
        }
        // Unknown codes are dropped, never shown raw.
        while let start = result.range(of: "[em]"),
              let end = result.range(of: "[/em]", range: start.upperBound..<result.endIndex) {
            result.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return result
    }

    private static let commentEmojis: [String: String] = [
        "e400846": "😘", "e400874": "😴", "e400825": "😃", "e400847": "😙",
        "e400835": "😍", "e400873": "😳", "e400836": "😎", "e400867": "😭",
        "e400832": "😊", "e400837": "😏", "e400875": "😫", "e400831": "😉",
        "e400855": "😡", "e400823": "😄", "e400862": "😨", "e400844": "😖",
        "e400841": "😓", "e400830": "😈", "e400828": "😆", "e400833": "😋",
        "e400822": "😀", "e400843": "😕", "e400829": "😇", "e400824": "😂",
        "e400834": "😌", "e400877": "😷", "e400132": "🍉", "e400181": "🍺",
        "e401067": "☕️", "e400186": "🥧", "e400343": "🐷", "e400116": "🌹",
        "e400126": "🍃", "e400613": "💋", "e401236": "❤️", "e400622": "💔",
        "e400637": "💣", "e400643": "💩", "e400773": "🔪", "e400102": "🌛",
        "e401328": "🌞", "e400420": "👏", "e400914": "🙌", "e400408": "👍",
        "e400414": "👎", "e401121": "✋", "e400396": "👋", "e400384": "👉",
        "e401115": "✊", "e400402": "👌", "e400905": "🙈", "e400906": "🙉",
        "e400907": "🙊", "e400562": "👻", "e400932": "🙏", "e400644": "💪",
        "e400611": "💉", "e400185": "🎁", "e400655": "💰", "e400325": "🐥",
        "e400612": "💊", "e400198": "🎉", "e401685": "⚡️", "e400631": "💝",
        "e400768": "🔥", "e400432": "👑",
    ]
}

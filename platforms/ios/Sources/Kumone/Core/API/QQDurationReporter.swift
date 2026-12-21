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
        await flushPendingSegments()
        let outcome = await sendSegment(segment)
        if case .preSendFailed(let reason) = outcome {
            queuePending(segment)
            log(.info, "QQ 上报待补",
                "歌曲《\(segment.song.title)》\(segment.seconds) 秒待补报：\(reason)")
        }
    }

    private func flushPendingSegments() async {
        guard !pendingSegments.isEmpty else { return }
        let queued = pendingSegments
        pendingSegments = []
        for segment in queued {
            let outcome = await sendSegment(segment)
            if case .preSendFailed = outcome {
                queuePending(segment)
            }
        }
    }

    private func queuePending(_ segment: QQReportSegment) {
        pendingSegments.append(segment)
        if pendingSegments.count > 20 {
            pendingSegments.removeFirst(pendingSegments.count - 20)
        }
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

        guard let cred = await credentials() else {
            return .preSendFailed("QQ 凭证不可用")
        }
        // Device identity first (fix173): GetSession and
        // the report comm must carry the bootstrapped
        // QIMEI; without it the statistics gateway sees
        // an unregistered device profile.
        await ensureDeviceBootstrap()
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

        let baselineToday = await readTodaySeconds(cred: cred)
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
            if Task.isCancelled { return .uncertain("请求被取消") }
            return .uncertain("网络请求失败")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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
            let data = try await musicu(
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
        guard let data = try? await musicu(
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
            for delay in [5, 15, 40] {
                try? await Task.sleep(for: .seconds(delay))
                guard let baselineToday else {
                    if let today = await self.readTodaySeconds(cred: cred) {
                        self.log(.info, "QQ 上报已接收，回读未确认",
                            "歌曲《\(title)》上报 \(reportedSeconds) 秒；无上报前基线，今日有效时长现 \(today) 秒，待官方 App 对数")
                    }
                    return
                }
                if let today = await self.readTodaySeconds(cred: cred),
                   today > baselineToday {
                    self.log(.info, "QQ 上报已入账确认",
                        "歌曲《\(title)》上报 \(reportedSeconds) 秒；今日有效时长 \(baselineToday) → \(today) 秒（+\(today - baselineToday)）")
                    return
                }
            }
            self.log(.info, "QQ 上报已接收，回读未确认",
                "歌曲《\(title)》上报 \(reportedSeconds) 秒；今日有效时长未见增量，待官方 App 对数")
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
                  let refreshed = await credentials() else {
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

    /// Session-expired wire codes (plugin EXPIRED_CODES).
    private static let expiredSessionCodes: Set<Int> = [1000, 4000, 104400, 104401]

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
    func readOfficialCounts() async -> QQOfficialCounts? {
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
                counts.powerValue = Self.intValue(power["value"])
                    ?? Self.intValue(power["currentValue"])
            }
            logRead("QueryLevelDetailPage 字段命中",
                    "todayLT=\(counts.todaySeconds.map(String.init) ?? "无") level=\(counts.level.map(String.init) ?? "无") 称号=\(counts.levelName ?? "无") power键=\(power.map { Self.keyNames($0) } ?? "无powerInfo") 键=\(Self.keyNames(levelPage))")
        }
        let rule = await readCall(
            module: "music.soundPower.SoundPowerSvr",
            method: "QueryHugevipLevelRule",
            param: [:], cred: cred)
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
            cred: cred)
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
    private func readCall(
        module: String, method: String, param: [String: Any], cred: QQCredentials
    ) async -> [String: Any]? {
        do {
            return try await musicu(module: module, method: method, param: param, cred: cred)
        } catch let error as QQReportError {
            if let code = error.code, Self.expiredSessionCodes.contains(code),
               let refreshed = await credentials() {
                logRead("\(method) 会话过期重试", "code=\(code) 已刷新凭证重试一次")
                do {
                    return try await musicu(
                        module: module, method: method, param: param, cred: refreshed)
                } catch let retryError as QQReportError {
                    logRead("\(method) 重试失败",
                            "code=\(retryError.code.map(String.init) ?? "无") \(retryError.detail)")
                    return nil
                } catch {
                    logRead("\(method) 重试失败", "请求未完成")
                    return nil
                }
            }
            logRead("\(method) 失败", "code=\(error.code.map(String.init) ?? "无") \(error.detail)")
            return nil
        } catch {
            logRead("\(method) 失败", "请求未完成")
            return nil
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
        await ensureDeviceBootstrap()
        guard let data = try? await musicu(
            module: "music.soundPower.SoundPowerSvr",
            method: "QueryLevelDetailPage",
            param: [:], cred: cred) else { return nil }
        return Self.intValue(data["todayLT"])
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
        for shape in ladder {
            if Task.isCancelled { return nil }
            let bar = await readCall(
                module: "music.individuation.ListenReportSvr",
                method: "GetBar",
                param: yearParam(year: currentYear, shape: shape),
                cred: cred)
            if let bar {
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
            return nil
        }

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
            songMid = try await resolveSongMid(numericID: numericID, cred: cred)
        }
        guard !songMid.isEmpty else {
            throw QQReportError(detail: "歌曲缺少 songmid")
        }
        if mediaMid == nil {
            mediaMid = mediaMidCache[songMid]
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
            if let mediaMid { mediaMidCache[songMid] = mediaMid }
        }
        guard let resolved = Self.intValue(trackInfo["id"]) ?? knownNumeric,
              resolved > 0 else {
            throw QQReportError(detail: "歌曲详情未返回数字编号")
        }
        cacheNumericID(resolved, songMid: songMid)
        return (songMid, resolved, mediaMid)
    }

    private var mediaMidCache: [String: String] = [:]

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
        if let until = vkeyFailureCooldownUntil[cacheKey], until > Date() {
            log(.info, "QQ vkey 补取冷却中",
                "songmid=\(songMid) 上次补取失败冷却未过，本段不上报")
            return nil
        }
        let pref = (mediaMid?.isEmpty == false) ? mediaMid! : songMid
        var filenames: [String] = []
        for prefix in ["M500", "M800"] {
            for name in ["\(prefix)\(songMid)\(pref).mp3", "\(prefix)\(pref).mp3",
                         "\(prefix)\(songMid)\(songMid).mp3", "\(prefix)\(songMid).mp3"]
            where !filenames.contains(name) {
                filenames.append(name)
            }
        }
        let guid = deviceGUID()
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
                "param": [
                    "filename": filenames, "guid": guid,
                    "songmid": filenames.map { _ in songMid },
                    "songtype": filenames.map { _ in 0 },
                    "uin": cred.musicID, "loginflag": 1, "platform": "20",
                ],
            ],
        ]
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
            if Task.isCancelled {
                log(.info, "QQ vkey 补取取消", "songmid=\(songMid) 请求被取消")
                return nil
            }
            return fail("网络请求失败", transport: true)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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
            let expired = Self.expiredSessionCodes.contains(topCode)
                || Self.expiredSessionCodes.contains(reqCode)
            return fail("topCode=\(topCode) reqCode=\(reqCode)\(expired ? "（会话过期码）" : "")",
                        transport: false)
        }
        guard let reqData = block?["data"] as? [String: Any],
              let infos = reqData["midurlinfo"] as? [[String: Any]] else {
            return fail("响应缺少 midurlinfo 键=\(block.map { Self.keyNames($0) } ?? "无 req_0")",
                        transport: false)
        }
        for (index, info) in infos.enumerated() {
            if let vkey = info["vkey"] as? String, !vkey.isEmpty {
                vkeyCache[cacheKey] = (vkey, Date())
                log(.info, "QQ vkey 补取成功",
                    "songmid=\(songMid) 命中文件名序号=\(index) mediaMid=\(mediaMid != nil ? "有" : "无")")
                return vkey
            }
            if let purl = info["purl"] as? String, !purl.isEmpty,
               let components = URLComponents(string: purl),
               let vkey = components.queryItems?.first(where: { $0.name == "vkey" })?.value,
               !vkey.isEmpty {
                vkeyCache[cacheKey] = (vkey, Date())
                log(.info, "QQ vkey 补取成功",
                    "songmid=\(songMid) 命中文件名序号=\(index) mediaMid=\(mediaMid != nil ? "有" : "无")")
                return vkey
            }
        }
        let results = infos.map { Self.intValue($0["result"]).map(String.init) ?? "无" }
            .joined(separator: ",")
        let echoed = Self.stringValue(reqData["uin"])
        let echoText = echoed == nil ? "无回显" : (echoed == "0" || echoed!.isEmpty ? "回显0（登录未被识别）" : "有回显")
        return fail("midurlinfo 无可用 vkey results=[\(results)] uin=\(echoText)",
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
            if Task.isCancelled { throw CancellationError() }
            throw QQReportError(detail: "网络请求失败")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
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
        _ = await QQMusicSessionStore.shared.freshCookie()
    }

    private func credentials() async -> QQCredentials? {
        guard let cookie = await QQMusicSessionStore.shared.freshCookie(),
              !cookie.isEmpty else { return nil }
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
            if Task.isCancelled { throw CancellationError() }
            throw QQHostMusicuError(code: nil, detail: "QQ 评论请求失败")
        }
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
            if Task.isCancelled { throw CancellationError() }
            throw QQHostMusicuError(code: nil, detail: "QQ 热门评论请求失败")
        }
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


// MARK: - Official listening report (fix214)

private enum QQOfficialBarKind {
    case week
    case month
    case year
}

extension QQDurationReporter {
    /// Host-direct QQ official report bundle: week bars,
    /// previous-week total, 30-day average, month curve,
    /// year totals and rank-derived artist aggregates.
    /// Every leg degrades alone and logs the wire shape
    /// it hit, so a device log can name the exact field
    /// forms the official service answered with.
    func officialReportBundle() async -> QQOfficialBundle? {
        guard let cred = await credentials() else {
            logRead("官方报告跳过", "无可用 QQ 登录凭证")
            return nil
        }
        await ensureDeviceBootstrap()
        var bundle = QQOfficialBundle()
        var anySuccess = false

        let weekBar = await readCall(
            module: "music.individuation.ListenReportSvr",
            method: "GetBar",
            param: ["type": 2, "optionType": 1, "token": "", "uin": "", "version": "v2"],
            cred: cred)
        var token = ""
        var availableDates: [String] = []
        if let weekBar {
            anySuccess = true
            token = Self.stringValue(weekBar["token"]) ?? ""
            availableDates = Self.availableDateTexts(in: weekBar)
            bundle.weekBars = Self.fillQQWeekBars(
                Self.officialBars(in: weekBar, kind: .week))
            let barsSum = bundle.weekBars.compactMap(\.seconds).reduce(0, +)
            bundle.weekTotalSeconds = Self.barListenSeconds(in: weekBar)
                ?? (bundle.weekBars.isEmpty ? nil : barsSum)
            logRead("官方报告 GetBar周 字段命中",
                    "bars=\(bundle.weekBars.count) barsSum=\(barsSum) totalSeconds=\(bundle.weekTotalSeconds.map(String.init) ?? "无") \(Self.barShapeSummary(weekBar)) availableDates=\(availableDates.prefix(6).joined(separator: ",")) token=\(token.isEmpty ? "无" : "有")")
        }

        // Month first (fix216): its daily bars are the
        // fallback source for the previous-week total
        // and the 30-day average when the week-flip
        // leg answers with the current week again.
        let month = await officialMonthData(
            token: token, availableDates: availableDates, cred: cred)
        if let month {
            anySuccess = true
            bundle.monthPoints = month.points
            bundle.thirtyDayAverageSeconds = month.thirtyDayAverage
        }

        let weekAnchor = bundle.weekBars.first?.date ?? Date()
        if let previous = await officialBar(
            type: 2, date: weekAnchor.addingTimeInterval(-7 * 24 * 3_600),
            token: token, availableDates: availableDates, cred: cred,
            label: "GetBar上周") {
            let previousBars = Self.officialBars(in: previous, kind: .week)
            let currentDays = Set(bundle.weekBars.compactMap { point in
                point.date.map { Calendar.current.startOfDay(for: $0) }
            })
            let previousDays = Set(previousBars.compactMap { point in
                point.date.map { Calendar.current.startOfDay(for: $0) }
            })
            if !previousDays.isEmpty, previousDays == currentDays {
                // The date parameter did not move the
                // period (build-192 prevWeek == week):
                // derive last week from official daily
                // bars instead of publishing a fake
                // equal total.
                logRead("官方报告 GetBar上周同载荷",
                        "上周柱日期与本周相同，日期参数未生效，改用官方每日柱汇总")
                bundle.previousWeekTotalSeconds = month?.dailyBars
                    .filter { point in
                        guard let date = point.date else { return false }
                        let day = Calendar.current.startOfDay(for: date)
                        return day >= weekAnchor.addingTimeInterval(-7 * 24 * 3_600)
                            && day < weekAnchor
                    }
                    .compactMap(\.seconds).reduce(0, +)
                if bundle.previousWeekTotalSeconds == 0 {
                    bundle.previousWeekTotalSeconds = nil
                }
            } else {
                anySuccess = true
                bundle.previousWeekTotalSeconds = Self.barListenSeconds(in: previous)
                    ?? (previousBars.isEmpty ? nil : previousBars.compactMap(\.seconds).reduce(0, +))
            }
        }
        if bundle.thirtyDayAverageSeconds == nil {
            var sum = 0
            var weeks = 0
            var seenWeekDays = Set(bundle.weekBars.compactMap { point in
                point.date.map { Calendar.current.startOfDay(for: $0) }
            })
            for offset in 1...4 {
                if Task.isCancelled { break }
                let date = weekAnchor.addingTimeInterval(TimeInterval(-offset * 7 * 24 * 3_600))
                guard let bar = await officialBar(
                    type: 2, date: date, token: token,
                    availableDates: availableDates, cred: cred,
                    label: "GetBar翻周\(offset)") else { continue }
                // Skip payloads whose bar dates repeat
                // a week already counted (fix216: the
                // date parameter may not move).
                let flipDays = Set(Self.officialBars(in: bar, kind: .week).compactMap { point in
                    point.date.map { Calendar.current.startOfDay(for: $0) }
                })
                if !flipDays.isEmpty, !flipDays.isDisjoint(with: seenWeekDays) {
                    continue
                }
                seenWeekDays.formUnion(flipDays)
                if let seconds = Self.barListenSeconds(in: bar) {
                    sum += min(max(seconds, 0), 366 * 24 * 3_600)
                    weeks += 1
                }
            }
            if weeks > 0 {
                bundle.thirtyDayAverageSeconds = Double(sum) / Double(weeks * 7)
                logRead("官方报告 30天均线翻周兜底",
                        "weeks=\(weeks) sum=\(sum) avg=\(bundle.thirtyDayAverageSeconds ?? 0)")
            }
        }

        if let rank = await officialRank(type: 2, cred: cred, label: "GetRank周") {
            anySuccess = true
            bundle.weekArtists = rank.artists
        }
        if let rank = await officialRank(type: 3, cred: cred, label: "GetRank月") {
            anySuccess = true
            bundle.monthArtists = rank.artists
            bundle.monthTitles = rank.titles
        } else if let rank = await officialRank(type: 2, cred: cred, label: "GetRank月兜底周") {
            bundle.monthArtists = rank.artists
            bundle.monthTitles = rank.titles
        }

        let years = await officialYears(
            token: token, availableDates: availableDates, cred: cred)
        if !years.points.isEmpty {
            anySuccess = true
            bundle.years = years.points
        }
        for point in bundle.years {
            guard let date = point.date else { continue }
            let year = Calendar.current.component(.year, from: date)
            if let rank = await officialRank(
                type: 4, date: date, token: token,
                availableDates: availableDates, cred: cred,
                label: "GetRank年\(year)"),
               let top = rank.artists.first {
                bundle.yearTopArtists[year] = top
            }
        }

        logRead("官方报告结果",
                "weekBars=\(bundle.weekBars.count) weekTotal=\(bundle.weekTotalSeconds.map(String.init) ?? "无") prevWeek=\(bundle.previousWeekTotalSeconds.map(String.init) ?? "无") monthPoints=\(bundle.monthPoints.count) years=\(bundle.years.count) weekArtists=\(bundle.weekArtists.count)")
        return anySuccess ? bundle : nil
    }

    private func officialBar(
        type: Int, date: Date, token: String,
        availableDates: [String], cred: QQCredentials, label: String
    ) async -> [String: Any]? {
        let cal = Calendar.current
        let compact = OfficialReportDates.compactDay(date)
        let dashed = OfficialReportDates.dashedDay(date)
        let monthCompact = OfficialReportDates.compactMonth(date)
        let monthDashed = OfficialReportDates.dashedMonth(date)
        let year = cal.component(.year, from: date)
        var shapes: [(name: String, value: Any?)] = []
        if let verbatim = availableDates.first(where: {
            $0.contains(compact) || $0.contains(dashed)
                || $0.contains(monthCompact) || $0.contains(monthDashed)
                || (type == 4 && $0.contains(String(year)))
        }) {
            shapes.append(("verbatim", verbatim))
        }
        shapes.append(("yyyyMMdd", compact))
        shapes.append(("yyyy-MM-dd", dashed))
        shapes.append(("yyyyMM", monthCompact))
        shapes.append(("yyyy-MM", monthDashed))
        shapes.append(("numericYear", year))
        shapes.append(("yyyy", String(year)))
        shapes.append(("dateless", nil))
        for shape in shapes {
            if Task.isCancelled { return nil }
            var param: [String: Any] = ["type": type, "optionType": 1,
                                        "token": token, "uin": "", "version": "v2"]
            if let value = shape.value { param["date"] = value }
            if let bar = await readCall(
                module: "music.individuation.ListenReportSvr",
                method: "GetBar", param: param, cred: cred) {
                logRead("官方报告 \(label) 形状命中",
                        "形状=\(shape.name) \(Self.barShapeSummary(bar))")
                return bar
            }
        }
        logRead("官方报告 \(label) 全形状失败",
                "阶梯=\(shapes.map(\.name).joined(separator: ","))")
        return nil
    }

    private func officialMonthData(
        token: String, availableDates: [String], cred: QQCredentials
    ) async -> (points: [OfficialBarPoint], thirtyDayAverage: Double?, dailyBars: [OfficialBarPoint])? {
        let now = Date()
        guard let current = await officialBar(
            type: 3, date: now, token: token,
            availableDates: availableDates, cred: cred, label: "GetBar月") else {
            return nil
        }
        let currentBars = Self.officialBars(in: current, kind: .month)
        let monthly = currentBars.filter { point in
            guard let date = point.date else { return false }
            return Calendar.current.component(.day, from: date) == 1
        }
        if monthly.count >= 3 {
            let points = Array(monthly.suffix(6))
            logRead("官方报告 GetBar月 字段命中",
                    "形态=逐月 points=\(points.map { "\($0.label)=\($0.seconds.map(String.init) ?? "无")s/\($0.count.map(String.init) ?? "无")首" }.joined(separator: ",")) \(Self.barShapeSummary(current))")
            return (points, nil, currentBars)
        }
        var points: [OfficialBarPoint] = []
        let cal = Calendar.current
        let currentMonthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now
        var thirtyDayAverage: Double?
        if !currentBars.isEmpty {
            let daily = currentBars.compactMap(\.seconds)
            if !daily.isEmpty {
                thirtyDayAverage = Double(daily.reduce(0, +)) / Double(max(daily.count, 1))
            }
        }
        for offset in stride(from: -5, through: 0, by: 1) {
            if Task.isCancelled { break }
            guard let monthDate = cal.date(byAdding: .month, value: offset, to: currentMonthStart) else { continue }
            let payload: [String: Any]?
            if offset == 0 {
                payload = current
            } else {
                payload = await officialBar(
                    type: 3, date: monthDate, token: token,
                    availableDates: availableDates, cred: cred,
                    label: "GetBar翻月\(offset)")
            }
            guard let payload else { continue }
            let bars = Self.officialBars(in: payload, kind: .month)
            // fix216: listenTime.listenCnt answered 0
            // while seconds were real (build-192), so
            // the daily-bar count sum wins when it is
            // positive; a zero listenCnt only counts
            // when no bar count exists.
            let barCountSum = bars.compactMap(\.count).reduce(0, +)
            let headerCount = Self.intValue((payload["listenTime"] as? [String: Any])?["listenCnt"])
                ?? Self.findCount(in: payload, keys: ["listenCnt"])
            let count = barCountSum > 0 ? barCountSum : headerCount
            let seconds = Self.barListenSeconds(in: payload)
                ?? (bars.isEmpty ? nil : bars.compactMap(\.seconds).reduce(0, +))
            points.append(OfficialBarPoint(
                id: "qq-month-\(OfficialReportDates.compactMonth(monthDate))",
                label: "\(cal.component(.month, from: monthDate))月",
                date: monthDate, seconds: seconds, count: count,
                isCurrent: offset == 0))
        }
        logRead("官方报告 GetBar月 字段命中",
                "形态=翻月 points=\(points.map { "\($0.label)=\($0.seconds.map(String.init) ?? "无")s/\($0.count.map(String.init) ?? "无")首" }.joined(separator: ",")) \(Self.barShapeSummary(current))")
        return points.isEmpty ? nil : (points, thirtyDayAverage, currentBars)
    }

    private func officialYears(
        token: String, availableDates: [String], cred: QQCredentials
    ) async -> (points: [OfficialBarPoint], years: [Int]) {
        let cal = Calendar.current
        let currentYear = cal.component(.year, from: Date())
        guard let first = await officialBar(
            type: 4, date: Date(), token: token,
            availableDates: availableDates, cred: cred, label: "GetBar年") else {
            return ([], [])
        }
        // fix216: the type-4 payload's own bar array
        // may already carry one point per year; read
        // those before per-year requests, and always
        // include the current year (build-192 listed
        // 2021–2025 only).
        var barYearPoints: [Int: OfficialBarPoint] = [:]
        for point in Self.officialBars(in: first, kind: .year) {
            guard let date = point.date else { continue }
            let year = cal.component(.year, from: date)
            if year >= 2000 { barYearPoints[year] = point }
        }
        var years = Self.reportYears(in: first).compactMap(Int.init)
        if years.isEmpty {
            years = Self.reportYears(fromTexts: availableDates).compactMap(Int.init)
        }
        years.append(contentsOf: barYearPoints.keys)
        if !years.contains(currentYear) { years.append(currentYear) }
        if years.isEmpty {
            years = Array((currentYear - 5)...currentYear)
        }
        years = Array(Array(Set(years)).sorted().suffix(12))
        var points: [OfficialBarPoint] = []
        var emptyStreak = 0
        for year in years {
            if Task.isCancelled { break }
            guard let yearDate = OfficialReportDates.make(year: year, month: 1, day: 1) else { continue }
            let payload: [String: Any]?
            if year == currentYear {
                payload = first
            } else {
                payload = await officialBar(
                    type: 4, date: yearDate, token: token,
                    availableDates: availableDates, cred: cred,
                    label: "GetBar逐年\(year)")
            }
            guard let payload else {
                emptyStreak += 1
                if !points.isEmpty, emptyStreak >= 3 { break }
                continue
            }
            let barPoint = barYearPoints[year]
            let seconds = Self.barListenSeconds(in: payload) ?? barPoint?.seconds
            let headerCount = Self.intValue((payload["listenTime"] as? [String: Any])?["listenCnt"])
                ?? Self.findCount(in: payload, keys: ["listenCnt"])
            let count = (barPoint?.count ?? 0) > 0 ? barPoint?.count : headerCount
            points.append(OfficialBarPoint(
                id: "qq-year-\(year)", label: "\(year)", date: yearDate,
                seconds: seconds, count: count, isCurrent: year == currentYear))
            if (seconds ?? 0) > 0 || (count ?? 0) > 0 {
                emptyStreak = 0
            } else {
                emptyStreak += 1
                if points.contains(where: { ($0.seconds ?? 0) > 0 }), emptyStreak >= 3 { break }
            }
        }
        logRead("官方报告 GetBar年 字段命中",
                "points=\(points.map { "\($0.label)=\($0.seconds.map(String.init) ?? "无")s/\($0.count.map(String.init) ?? "无")首" }.joined(separator: ","))")
        return (points, years)
    }

    private func officialRank(
        type: Int, date: Date? = nil, token: String = "",
        availableDates: [String] = [], cred: QQCredentials, label: String
    ) async -> (artists: [OfficialArtistRank], titles: [String])? {
        var param: [String: Any] = ["type": type, "uin": "", "version": "v2", "token": token]
        if let date {
            param["date"] = OfficialReportDates.compactDay(date)
        }
        var payload = await readCall(
            module: "music.individuation.ListenReportSvr",
            method: "GetRank", param: param, cred: cred)
        if payload == nil, date != nil {
            param["date"] = OfficialReportDates.compactMonth(date!)
            payload = await readCall(
                module: "music.individuation.ListenReportSvr",
                method: "GetRank", param: param, cred: cred)
        }
        if payload == nil, date != nil {
            param.removeValue(forKey: "date")
            payload = await readCall(
                module: "music.individuation.ListenReportSvr",
                method: "GetRank", param: param, cred: cred)
        }
        guard let payload else { return nil }
        let parsed = Self.officialRankArtists(in: payload)
        logRead("官方报告 \(label) 字段命中",
                "artists=\(parsed.artists.count) titles=\(parsed.titles.count) 键=\(Self.keyNames(payload))")
        return parsed.artists.isEmpty && parsed.titles.isEmpty ? nil : parsed
    }

    /// Fill a Sunday–Saturday week grid (fix216):
    /// sparse official bars still render seven
    /// columns; the grid anchors on the bars' own
    /// dates when present, else on today.
    private static func fillQQWeekBars(_ bars: [OfficialBarPoint]) -> [OfficialBarPoint] {
        guard !bars.isEmpty else { return bars }
        let cal = Calendar.current
        let dated = bars.compactMap(\.date)
        let anchor = dated.max() ?? Date()
        let anchorDay = cal.startOfDay(for: anchor)
        let weekday = cal.component(.weekday, from: anchorDay)
        guard let sunday = cal.date(byAdding: .day, value: -(weekday - 1), to: anchorDay) else {
            return bars
        }
        var byDay: [Date: OfficialBarPoint] = [:]
        for bar in bars {
            if let date = bar.date { byDay[cal.startOfDay(for: date)] = bar }
        }
        let today = cal.startOfDay(for: Date())
        var filled: [OfficialBarPoint] = []
        for index in 0..<7 {
            guard let day = cal.date(byAdding: .day, value: index, to: sunday) else { continue }
            if let existing = byDay[day] {
                var point = existing
                point.isCurrent = day == today
                filled.append(point)
            } else {
                filled.append(OfficialBarPoint(
                    id: "qq-week-fill-\(index)",
                    label: OfficialReportFormat.weekdayShort(day),
                    date: day, seconds: 0, count: nil,
                    isCurrent: day == today))
            }
        }
        return filled.isEmpty ? bars : filled
    }

    /// Wire-shape summary for GetBar diagnostics
    /// (fix216): bar count, first bar entry keys,
    /// and the listenTime/week/today sub-objects.
    private static func barShapeSummary(_ payload: [String: Any]) -> String {
        var parts = ["键=\(keyNames(payload))"]
        if let bar = payload["bar"] as? [Any] {
            parts.append("bar=\(bar.count)条")
            if let first = bar.first as? [String: Any] {
                parts.append("bar首条键=\(keyNames(first))")
            }
        } else {
            parts.append("bar=缺失")
        }
        if let listenTime = payload["listenTime"] as? [String: Any] {
            parts.append("listenTime键=\(keyNames(listenTime))")
        }
        if let week = payload["week"] as? [String: Any] {
            parts.append("week键=\(keyNames(week))")
        }
        if let today = payload["today"] as? [String: Any] {
            parts.append("today键=\(keyNames(today))")
        }
        return parts.joined(separator: " ")
    }

    private static func officialBars(
        in payload: [String: Any], kind: QQOfficialBarKind
    ) -> [OfficialBarPoint] {
        // fix216: the payload's own `bar` array is the
        // period series; a best-of-all-arrays pick can
        // land on friendRank or another side array
        // (build-192 weekBars=3). Parse `bar` first
        // and only fall back to the generic scan when
        // it yields nothing.
        var arrays: [[[String: Any]]] = []
        if let bar = payload["bar"] as? [Any] {
            let dicts = bar.compactMap { $0 as? [String: Any] }
            if !dicts.isEmpty { arrays.append(dicts) }
        }
        arrays.append(contentsOf: OfficialJSON.dictArrays(in: payload))
        var best: [OfficialBarPoint] = []
        for (arrayIndex, array) in arrays.enumerated() {
            var points: [OfficialBarPoint] = []
            for (index, entry) in array.enumerated() {
                let seconds = intValue(entry["listenTimeSec"])
                    ?? OfficialJSON.findDurationSeconds(
                        in: entry,
                        keys: ["listenTimeSec", "listenTime", "duration", "seconds",
                               "value", "playTime", "listenDuration"])
                let count = intValue(entry["listenCnt"])
                    ?? OfficialJSON.findInt(
                        in: entry, keys: ["listenCnt", "songCount", "count", "playCount"])
                let dateText = OfficialJSON.findString(
                    in: entry, keys: ["date", "day", "time", "name", "label", "title"])
                let date = OfficialReportDates.parse(dateText)
                guard seconds != nil || count != nil || date != nil else { continue }
                let label: String
                switch kind {
                case .week:
                    label = date.map { OfficialReportFormat.weekdayShort($0) } ?? "\(index + 1)"
                case .month:
                    label = date.map { "\(Calendar.current.component(.month, from: $0))月" } ?? "\(index + 1)"
                case .year:
                    label = date.map { "\(Calendar.current.component(.year, from: $0))" } ?? "\(index + 1)"
                }
                points.append(OfficialBarPoint(
                    id: "qq-bar-\(index)-\(dateText ?? "")",
                    label: label, date: date, seconds: seconds,
                    count: count, isCurrent: false))
            }
            if points.count > best.count { best = points }
            // The payload `bar` array wins outright
            // when it parsed (fix216).
            if arrayIndex == 0, payload["bar"] != nil, !best.isEmpty { break }
        }
        if best.count > 1, best.allSatisfy({ $0.date != nil }) {
            best.sort { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        }
        if !best.isEmpty {
            let today = Calendar.current.startOfDay(for: Date())
            var currentIndex = best.lastIndex(where: { point in
                guard let date = point.date else { return false }
                return Calendar.current.startOfDay(for: date) == today
            })
            if currentIndex == nil { currentIndex = best.indices.last }
            if let currentIndex { best[currentIndex].isCurrent = true }
        }
        return best
    }

    private static func officialRankArtists(
        in payload: [String: Any]
    ) -> (artists: [OfficialArtistRank], titles: [String]) {
        var rows: [[String: Any]] = []
        if let rank = payload["rank"] as? [Any] {
            rows = rank.compactMap { $0 as? [String: Any] }
        }
        if rows.isEmpty {
            for array in OfficialJSON.dictArrays(in: payload) {
                if array.contains(where: { $0["track"] != nil || $0["listenCnt"] != nil }) {
                    rows = array
                    break
                }
            }
        }
        var titles: [String] = []
        var totals: [String: (name: String, avatar: URL?, seconds: Int, count: Int)] = [:]
        var order: [String] = []
        for row in rows {
            let track = (row["track"] as? [String: Any]) ?? row
            let title = stringValue(track["name"]) ?? stringValue(track["title"])
                ?? stringValue(track["songname"]) ?? stringValue(track["songName"])
            if let title, !title.isEmpty { titles.append(title) }
            let playCount = max(intValue(row["listenCnt"]) ?? intValue(track["listenCnt"]) ?? 1, 1)
            let durationSeconds = officialTrackDurationSeconds(track)
            let singers = officialSingers(in: track)
            guard !singers.isEmpty else { continue }
            for singer in singers {
                let key = singer.mid ?? singer.name
                if totals[key] == nil { order.append(key) }
                var current = totals[key] ?? (name: singer.name, avatar: singer.avatar, seconds: 0, count: 0)
                current.seconds += durationSeconds * playCount
                current.count += playCount
                if current.avatar == nil { current.avatar = singer.avatar }
                totals[key] = current
            }
        }
        let artists = order.compactMap { key -> OfficialArtistRank? in
            guard let total = totals[key] else { return nil }
            return OfficialArtistRank(
                id: "qq-artist-\(key)", name: total.name,
                avatarURL: total.avatar,
                estimatedSeconds: total.seconds, playCount: total.count)
        }.sorted { $0.estimatedSeconds > $1.estimatedSeconds }
        return (Array(artists.prefix(10)), titles)
    }

    private static func officialTrackDurationSeconds(_ track: [String: Any]) -> Int {
        if let interval = intValue(track["interval"]), interval > 0 {
            return interval > 10_000 ? interval / 1_000 : interval
        }
        if let duration = OfficialJSON.findDurationSeconds(
            in: track, keys: ["duration", "durationMs", "dt", "time"]) {
            return duration
        }
        return 0
    }

    private static func officialSingers(
        in track: [String: Any]
    ) -> [(name: String, mid: String?, avatar: URL?)] {
        var singers: [(name: String, mid: String?, avatar: URL?)] = []
        let rawSingers = (track["singer"] as? [Any])
            ?? (track["singers"] as? [Any])
            ?? (track["artist"] as? [Any])
            ?? (track["artists"] as? [Any])
            ?? []
        for raw in rawSingers {
            guard let dict = raw as? [String: Any] else { continue }
            let name = stringValue(dict["name"]) ?? stringValue(dict["title"])
                ?? stringValue(dict["singerName"]) ?? ""
            guard !name.isEmpty else { continue }
            let mid = stringValue(dict["mid"]) ?? stringValue(dict["singerMid"])
                ?? stringValue(dict["singermid"])
            let avatarText = stringValue(dict["pic"]) ?? stringValue(dict["picUrl"])
                ?? stringValue(dict["avatar"]) ?? stringValue(dict["cover"])
            let avatar = avatarText.flatMap { URL(string: $0) }
                ?? mid.flatMap { URL(string: "https://y.gtimg.cn/music/photo_new/T001R300x300M000\($0).jpg") }
            singers.append((name: name, mid: mid, avatar: avatar))
        }
        if singers.isEmpty,
           let name = stringValue(track["singerName"]) ?? stringValue(track["artistName"])
            ?? stringValue(track["singer"]) {
            singers.append((name: name, mid: nil, avatar: nil))
        }
        return singers
    }
}

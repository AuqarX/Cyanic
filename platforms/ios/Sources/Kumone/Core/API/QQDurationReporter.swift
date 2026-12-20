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
    var follows: Int?
    var fans: Int?
    var listenSongs: Int?
    var todaySeconds: Int?
    var totalDurationSeconds: Int?

    var hasAnyField: Bool {
        level != nil || follows != nil || fans != nil
            || listenSongs != nil || todaySeconds != nil
            || totalDurationSeconds != nil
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
        let session: (uid: String, sid: String)
        do {
            session = try await ensureSession(cred: cred)
        } catch {
            return .preSendFailed("统计会话获取失败（\(describe(error))）")
        }
        let identity: (songMid: String, numericID: Int)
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
        } else if let fetched = await fetchVKey(songMid: identity.songMid, cred: cred) {
            vkey = fetched
            vkeySource = "补取"
        } else {
            log(.info, "QQ 上报跳过",
                "歌曲《\(segment.song.title)》无真实 vkey（补取失败），不上报")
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
            ("qq", cred.musicID),
            ("authst", cred.authst),
            ("tmeLoginType", String(cred.loginType)),
            ("uid", session.uid),
            ("sid", session.sid),
        ]
        let itemAttributes: [(String, String)] = [
            ("cmd", "1"),
            ("optime", String(optime)),
            ("QQ", cred.musicID),
            ("uid", session.uid),
            ("os", "10"),
            ("model", "MI 6"),
            ("version", "14.9.0.8"),
            ("songtype", "0"),
            ("playtype", "5"),
            ("songid", String(numericID)),
            ("audiotime", String(max(0, durationMS))),
            ("time", String(seconds)),
            ("play_duration_mi", String(seconds * 1_000)),
            ("vkey", vkey),
            ("co_singer", artistNames.joined(separator: ",")),
            ("timekey", timekey),
            ("string27", scene),
            ("nettype", "4"),
            ("paytype", "0"),
            ("filetype", "0"),
        ]
        var xml = "<root>"
        for (key, value) in comm {
            xml += "<\(key)>\(Self.xmlEscaped(value))</\(key)>"
        }
        xml += "<cid>228</cid><item"
        for (key, value) in itemAttributes {
            xml += " \(key)=\"\(Self.xmlEscaped(value))\""
        }
        xml += "/></root>"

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
        guard status == 200 else {
            return status >= 500
                ? .uncertain("HTTP \(status)")
                : .rejected("HTTP \(status)")
        }
        guard let code = Self.parseReportCode(data) else {
            return .uncertain("回执不可判读")
        }
        return code == 0 ? .accepted : .rejected("服务端 code=\(code)")
    }

    private static func timekey(optime: Int, seconds: Int, musicID: String) -> String {
        let digest = Insecure.MD5.hash(
            data: Data("\(optime)\(seconds)\(musicID)gk2$Lh-&l4#!4iow".utf8))
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    private static func scenePayload(seconds: Int) -> String {
        let object: [String: Int] = [
            "screen_on": 1, "app_in": 1,
            "app_time": seconds, "playpage_time": seconds,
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

    /// Host official read for the account card: homepage
    /// header counts plus SoundPower's level / today /
    /// total duration. Nil when no usable QQ credential
    /// exists; per-field nil when a read returned nothing
    /// readable.
    func readOfficialCounts() async -> QQOfficialCounts? {
        guard let cred = await credentials() else { return nil }
        var counts = QQOfficialCounts()
        if let data = try? await musicu(
            module: "music.UnifiedHomepage.UnifiedHomepageSrv",
            method: "GetHomepageHeader",
            param: ["uin": cred.encryptedID.isEmpty ? cred.musicID : cred.encryptedID,
                    "IsQueryTabDetail": 1],
            cred: cred) {
            counts.follows = Self.findCount(in: data, keys: [
                "followcount", "follownum", "followingcount", "followingnum", "followcnt"])
            counts.fans = Self.findCount(in: data, keys: [
                "fanscount", "fansnum", "followercount", "followernum", "fanscnt"])
            counts.listenSongs = Self.findCount(in: data, keys: [
                "listensongcount", "listeningsongcount", "totallistencount",
                "listencount", "listennum", "totallistentrackcount"])
            counts.level = Self.findCount(in: data, keys: ["level", "listenlevel"])
        }
        if let data = try? await musicu(
            module: "music.soundPower.SoundPowerSvr",
            method: "QueryLevelDetailPage",
            param: [:], cred: cred) {
            counts.todaySeconds = Self.findDuration(in: data, keys: [
                "todayduration", "todaytime", "todayseconds",
                "todaylistentime", "todayvalidtime", "todayvalidduration",
                "todaylistenminute", "todayminute"])
            counts.totalDurationSeconds = Self.findDuration(in: data, keys: [
                "totalduration", "totaltime", "totallistenduration",
                "totallistentime", "listentotalduration"])
            counts.level = counts.level ?? Self.findCount(in: data, keys: [
                "level", "soundpowerlevel", "listenlevel"])
        }
        return counts.hasAnyField ? counts : nil
    }

    private func readTodaySeconds(cred: QQCredentials) async -> Int? {
        guard let data = try? await musicu(
            module: "music.soundPower.SoundPowerSvr",
            method: "QueryLevelDetailPage",
            param: [:], cred: cred) else { return nil }
        return Self.findDuration(in: data, keys: [
            "todayduration", "todaytime", "todayseconds",
            "todaylistentime", "todayvalidtime", "todayvalidduration",
            "todaylistenminute", "todayminute"])
    }

    // MARK: - Identity and vkey resolution

    private func resolveIdentity(
        song: QQReportSong, cred: QQCredentials
    ) async throws -> (songMid: String, numericID: Int) {
        var songMid = song.songMid.trimmingCharacters(in: .whitespacesAndNewlines)
        var numericID = song.numericID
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
        if let numericID, numericID > 0 {
            return (songMid, numericID)
        }
        if let cached = cachedNumericID(songMid: songMid) {
            return (songMid, cached)
        }
        let data = try await musicu(
            module: "music.pf_song_detail_svr", method: "get_song_detail_yqq",
            param: ["song_type": 0, "song_mid": songMid], cred: cred)
        guard let trackInfo = data["track_info"] as? [String: Any],
              let resolved = Self.intValue(trackInfo["id"]), resolved > 0 else {
            throw QQReportError(detail: "歌曲详情未返回数字编号")
        }
        if let detailMid = trackInfo["mid"] as? String,
           !detailMid.isEmpty, detailMid != songMid {
            throw QQReportError(detail: "歌曲详情编号与 songmid 不一致")
        }
        cacheNumericID(resolved, songMid: songMid)
        return (songMid, resolved)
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

    private func fetchVKey(songMid: String, cred: QQCredentials) async -> String? {
        if let cached = vkeyCache[songMid],
           Date().timeIntervalSince(cached.fetchedAt) < 15 * 60 {
            return cached.vkey
        }
        if let until = vkeyFailureCooldownUntil[songMid], until > Date() {
            return nil
        }
        let filenames = [
            "M500\(songMid)\(songMid).mp3",
            "M500\(songMid).mp3",
            "M800\(songMid)\(songMid).mp3",
        ]
        let comm: [String: Any] = [
            "uin": Int(cred.musicID) ?? 0, "format": "json",
            "ct": 19, "cv": 0, "g_tk": Self.gtk(cred.authst),
            "authst": cred.authst,
        ]
        let payload: [String: Any] = [
            "comm": comm,
            "req_0": [
                "module": "vkey.GetVkeyServer", "method": "CgiGetVkey",
                "param": [
                    "filename": filenames, "guid": deviceGUID(),
                    "songmid": filenames.map { _ in songMid },
                    "songtype": filenames.map { _ in 0 },
                    "uin": cred.musicID, "loginflag": 1, "platform": "20",
                ],
            ],
        ]
        guard let root = try? await postMusicu(payload: payload, cred: cred),
              let block = root["req_0"] as? [String: Any],
              Self.intValue(block["code"]) == 0,
              let data = block["data"] as? [String: Any],
              let infos = data["midurlinfo"] as? [[String: Any]] else {
            vkeyFailureCooldownUntil[songMid] = Date().addingTimeInterval(3_600)
            return nil
        }
        for info in infos {
            if let vkey = info["vkey"] as? String, !vkey.isEmpty {
                vkeyCache[songMid] = (vkey, Date())
                return vkey
            }
            if let purl = info["purl"] as? String,
               let components = URLComponents(string: purl),
               let vkey = components.queryItems?.first(where: { $0.name == "vkey" })?.value,
               !vkey.isEmpty {
                vkeyCache[songMid] = (vkey, Date())
                return vkey
            }
        }
        vkeyFailureCooldownUntil[songMid] = Date().addingTimeInterval(3_600)
        return nil
    }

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
        let loginType: Int
        let encryptedID: String
        let cookieHeader: String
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
        let isWeChat = usableID(fields["wxuin"]) != nil
            || !(fields["wxopenid"] ?? "").isEmpty
        let loginType = fields["music_login_type"].flatMap(Int.init)
            ?? fields["tmelogintype"].flatMap(Int.init)
            ?? (isWeChat ? 1 : 2)
        let encryptedID = fields["encryptuin"] ?? fields["encrypt_uin"] ?? fields["euin"] ?? ""
        let order = ["uin", "wxuin", "p_uin", "wxopenid", "qm_keyst", "qqmusic_key",
                     "music_key", "wxskey", "wx_skey", "musickey", "p_skey", "skey",
                     "pt4_token", "str_musicid"]
        var pairs = order.compactMap { key in fields[key].map { "\(key)=\($0)" } }
        if usableID(fields["uin"]) == nil, let wxuin = fields["wxuin"], !wxuin.isEmpty {
            pairs.insert("uin=\(wxuin)", at: 0)
        }
        pairs.append("tmeLoginType=\(loginType)")
        return QQCredentials(
            musicID: musicID, authst: authst, loginType: loginType,
            encryptedID: encryptedID, cookieHeader: pairs.joined(separator: "; "))
    }

    private static let androidUserAgent = "QQMusic 14090008(android 10)"

    private func deviceFields() -> [(String, String)] {
        [
            ("ct", "11"), ("cv", "14090008"), ("v", "14090008"),
            ("chid", "10003505"), ("tmeAppID", "qqmusic"),
            ("QIMEI", ""), ("QIMEI36", ""),
            ("OpenUDID", openUDID()), ("udid", openUDID()),
            ("OpenUDID2", openUDID()), ("aid", androidID()),
            ("os_ver", "10"), ("phonetype", "MI 6"),
            ("devicelevel", "29"), ("newdevicelevel", "29"),
            ("rom", romFingerprint()),
        ]
    }

    private func deviceComm() -> [String: Any] {
        var comm: [String: Any] = [
            "ct": 11, "cv": 14090008, "v": 14090008,
            "chid": "10003505", "tmeAppID": "qqmusic",
            "QIMEI": "", "QIMEI36": "",
            "OpenUDID": openUDID(), "udid": openUDID(),
            "OpenUDID2": openUDID(), "aid": androidID(),
            "os_ver": "10", "phonetype": "MI 6",
            "devicelevel": "29", "newdevicelevel": "29",
            "rom": romFingerprint(),
        ]
        let defaults = UserDefaults.standard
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
}

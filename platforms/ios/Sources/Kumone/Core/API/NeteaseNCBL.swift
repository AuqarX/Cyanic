import Foundation

// NCBL v3 client-log reporting for NetEase playback history and
// cumulative listening duration.
//
// The weapi/eapi `feedback/weblog` events Cyanic used before only
// feed 最近播放 and the play-count ranking; the cumulative
// listening-duration ledger is fed by the desktop client's NCBL
// client-log channel (`_plv` at playback start, `_pld` at settle).
// This file ports the community-verified desktop implementation
// (api-enhanced `util/ncbl.js` + `module/scrobble_v1.js`, itself
// copied from folltoshe/netease-report-listen-song) to Swift:
//
// - ChaCha20 stream cipher implemented directly: CryptoKit only
//   exposes ChaChaPoly (AEAD), not the raw ChaCha20 stream NCBL
//   uses, so the RFC 8439 block function is written out here.
// - RSA-256 key wrap: the 256-bit modulus is far below SecKey's
//   supported RSA sizes, so the wrap is a direct modular
//   exponentiation over 32-bit limbs.
// - Body compression: a Zstandard frame made of raw (stored)
//   blocks. The Compression framework offers no Zstd compressor,
//   and a raw-block frame is a valid Zstd frame the ingest side
//   parses (the Coda history implementation verified exactly
//   this; its gzip fallback was received but never credited).
//
// The assembled payload was verified byte-identical to the JS
// reference for fixed key/uuid/sequence inputs, and the raw-block
// Zstd frame round-trips through an independent Zstd decoder.
//
// Restored 2026-12-20 (fix170, user decision): the built-in
// NCBL reporter is again the only listening-duration reporter;
// the host no longer dispatches segment events to the plugin's
// `reportPlayback`. Credentials come from the retained
// `NeteaseCookieJar` (same cookies.json storage), and the
// readback confirmation reads 最近播放 through the existing
// read-only catalogue path — sending never depends on the
// plugin, so plugin enabled/disabled states report identically.

/// Song fields one NCBL `_plv`/`_pld` pair reports. All values are
/// the real playback facts: `durationSeconds` is the song's total
/// length (`resource_time`), `bitrateKbps`/`level` describe the
/// stream actually served, `fee` is the catalogue fee flag.
struct NeteaseNCBLSong: Sendable {
    let trackID: Int
    let sourceID: Int
    let sourceName: String
    let durationSeconds: Int
    let bitrateKbps: Int
    let level: String
    let fee: Int
    let vipType: String
}

/// Three-state outcome of one NCBL report, mirroring the Coda
/// history implementation: `accepted` means the ingest endpoint
/// acknowledged the file (`successfiles`), `confirmed` means a
/// readback saw the play land in 最近播放, `unconfirmed` means
/// accepted but not (yet) visible on readback. A bare HTTP/business
/// 200 is never treated as credited on its own.
enum NeteaseNCBLOutcome: Sendable {
    case accepted
    case confirmed
    case unconfirmed
    case failed
}

@MainActor
enum NeteaseNCBLReporter {
    private static let uploadHosts = [
        "https://clientlog3.music.163.com",
        // First-party fallback the desktop client also configures;
        // used only when the primary host fails before the request
        // is established (TLS/connect), never to blindly re-send a
        // file the server may already have received.
        "https://music.163.com",
    ]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    /// Sends the `_plv` start record. Returns true when the ingest
    /// endpoint accepted the file.
    @discardableResult
    static func reportStart(song: NeteaseNCBLSong) async -> Bool {
        await upload(action: "_plv", song: song, playedSeconds: nil, interrupted: false)
            == .accepted
    }

    /// Sends the `_pld` settle record for one listened segment.
    /// `playedSeconds` is the real audible seconds of the segment,
    /// already capped by the caller at the media duration and the
    /// daily 24 h ceiling. Readback confirmation is the
    /// caller's to schedule (`confirmReadback` below,
    /// fix223 B2): the settle chain never waits on it,
    /// and retry decisions rest on acceptance, which
    /// the ingest already proved.
    static func reportFinish(
        song: NeteaseNCBLSong,
        playedSeconds: Int,
        interrupted: Bool
    ) async -> NeteaseNCBLOutcome {
        await upload(
            action: "_pld", song: song,
            playedSeconds: playedSeconds, interrupted: interrupted)
    }

    // MARK: - Upload

    private static func upload(
        action: String,
        song: NeteaseNCBLSong,
        playedSeconds: Int?,
        interrupted: Bool
    ) async -> NeteaseNCBLOutcome {
        // fix267: NCBL reads the cookie jar directly,
        // bypassing the plugin session path — the same
        // silent-expiry shape QQ had. Run the plugin's
        // proactive renewal check first (cheap when not
        // due) and write a renewed credential back to
        // the jar before reading it, so a session the
        // server is about to expire is renewed before
        // the report, not discovered after. No plugin /
        // no session: jar behaviour is unchanged.
        if let plugin = PluginManager.shared.platform(for: .netease),
           plugin.hasSession {
            await plugin.prepareSession()
            let snapshot = plugin.sessionCredentialsSnapshot
            if snapshot["MUSIC_U"]?.isEmpty == false {
                await PluginAccountBridge.shared.writeBack(
                    credentials: snapshot, nickname: nil,
                    for: .netease)
            }
        }
        guard let pairs = NeteaseCookieJar.shared.desktopCookiePairs() else {
            log(level: .warning, message: "NCBL 上报跳过：未登录",
                detail: "action=\(action) trackID=\(song.trackID)")
            return .failed
        }
        let context = NeteaseNCBLContext(pairs: pairs)
        let meta = Data(context.metaJSON.utf8)
        // The NCBL header carries meta/header lengths in UInt16
        // fields; a meta anywhere near that bound means a corrupt
        // cookie jar, so fail the report instead of trapping.
        guard meta.count < 60_000 else {
            log(level: .warning, message: "NCBL 上报跳过：meta 过长",
                detail: "action=\(action) metaBytes=\(meta.count)")
            return .failed
        }
        let record = NeteaseNCBLRecords.record(
            time: Int(Date().timeIntervalSince1970),
            action: action,
            data: action == "_plv"
                ? NeteaseNCBLRecords.plv(song: song)
                : NeteaseNCBLRecords.pld(
                    song: song,
                    playedSeconds: playedSeconds ?? 0, interrupted: interrupted))
        let payload = NeteaseNCBLCrypto.encrypt(
            meta: meta, body: Data(record.utf8))
        let multipart = NeteaseNCBLMultipart.build(payload: payload)

        for (index, host) in uploadHosts.enumerated() {
            guard let url = URL(string: "\(host)/api/clientlog/encrypt/upload?multiupload=true") else {
                continue
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue(
                "multipart/form-data; boundary=\(multipart.boundary)",
                forHTTPHeaderField: "Content-Type")
            request.setValue("https://music.163.com/di", forHTTPHeaderField: "Referer")
            request.setValue(
                NeteaseCookieJar.DesktopProfile.userAgent,
                forHTTPHeaderField: "User-Agent")
            request.setValue("gzip,deflate", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("zh-CN,zh;q=0.8", forHTTPHeaderField: "Accept-Language")
            request.setValue(context.cookieHeader, forHTTPHeaderField: "Cookie")
            request.httpBody = multipart.body
            do {
                let (data, response) = try await session.data(for: request)
                // fix222 面 C：NCBL 上报分桶（reporting；
                // 按主机尝试逐次记，兜底主机重试是新
                // 请求。改前此路径无网络计数）。
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                BatteryUsageStore.shared.recordNetwork(
                    bucket: .reporting,
                    bytesIn: Int64(data.count),
                    bytesOut: Int64(multipart.body.count),
                    failed: !(200..<300).contains(status))
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    log(level: .warning, message: "NCBL 上报被拒绝",
                        detail: "action=\(action) host=\(host) http=\((response as? HTTPURLResponse)?.statusCode ?? -1) file=\(multipart.fileName)")
                    return .failed
                }
                let accepted = NeteaseNCBLResponse.isAccepted(
                    data: data, fileName: multipart.fileName)
                log(
                    level: accepted ? .info : .warning,
                    message: accepted ? "NCBL 上报已接收" : "NCBL 上报未确认接收",
                    detail: "action=\(action) host=\(host) file=\(multipart.fileName) trackID=\(song.trackID)"
                        + (playedSeconds.map { " seconds=\($0)" } ?? "")
                        + " session=\(sessionKindLabel())")
                return accepted ? .accepted : .failed
            } catch {
                BatteryUsageStore.shared.recordNetwork(
                    bucket: .reporting,
                    bytesIn: 0,
                    bytesOut: Int64(multipart.body.count),
                    failed: true)
                // Only connection-establishment failures (TLS,
                // cannot connect, DNS) fall through to the fallback
                // host; a mid-flight failure may already have
                // delivered the file, so it is reported, not resent.
                if index + 1 < uploadHosts.count, isConnectFailure(error) {
                    continue
                }
                log(level: .warning, message: "NCBL 上报失败",
                    detail: "action=\(action) host=\(host) \(error.localizedDescription)")
                return .failed
            }
        }
        return .failed
    }

    private static func isConnectFailure(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .secureConnectionFailed, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    // MARK: - Readback confirmation

    /// Outcome of one batched readback (fix223 B2):
    /// which songs were seen landed, and whether the
    /// weekly ranking was fetched and applied to
    /// `ListeningSyncStore` (the merged replacement
    /// for the separate `refreshRemoteRecords` fetch).
    struct ReadbackOutcome: Sendable {
        var confirmedTrackIDs: Set<Int> = []
        var appliedWeekly = false
    }

    /// Batched readback confirmation (fix223 B2).
    /// Replaces the per-segment four-round poll
    /// (5/15/40/120 s, each round a recent-plays
    /// fetch plus a weekly-ranking fetch, plus a
    /// separate `refreshRemoteRecords` fetch after
    /// the flush) with two rounds at +5 s / +40 s
    /// checkpoints shared by every queued song: one
    /// weekly fetch per round both confirms
    /// membership and refreshes the account page
    /// (`applyRemoteRecords`), and the recent-plays
    /// fetch only runs for songs the weekly ranking
    /// has not shown yet. Same-track segments merge
    /// into one entry (caller dedups by trackID).
    /// `deadline` reads the live background-tail
    /// budget: a round that would start past it
    /// ends every remaining song as unconfirmed
    /// instead of fetching, so the readback tail
    /// is bounded by the tail assertion; when
    /// playback resumes the budget lifts (nil) and
    /// the batch simply continues. Confirmation
    /// is diagnostic only — acceptance already
    /// proved ingest, and the weekly settlement
    /// remains the account of record for the total.
    static func confirmReadback(
        songs: [NeteaseNCBLSong],
        deadline: @MainActor () -> Date?
    ) async -> ReadbackOutcome {
        var outcome = ReadbackOutcome()
        guard !songs.isEmpty else { return outcome }
        guard let uid = AccountStore.shared.profile?.userId else {
            for song in songs { logUnconfirmed(song: song) }
            return outcome
        }
        var remaining = songs
        // Checkpoints at +5 s and +40 s (sleeps 5 + 35).
        for delay in [5.0, 35.0] {
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                for song in remaining { logUnconfirmed(song: song) }
                return outcome
            }
            if let deadline = deadline(), Date() >= deadline {
                for song in remaining { logUnconfirmed(song: song) }
                return outcome
            }
            guard AccountStore.shared.isLoggedIn else {
                for song in remaining { logUnconfirmed(song: song) }
                return outcome
            }
            // Weekly ranking first: one fetch confirms
            // membership and refreshes the account
            // page (the merged refreshRemoteRecords).
            if let records = try? await LXCatalogService.playRecords(userID: uid, week: true) {
                if ListeningSyncStore.shared.applyRemoteRecords(records, uid: uid) {
                    outcome.appliedWeekly = true
                }
                let landed = Set(records.map(\.song.id))
                remaining = remaining.filter { song in
                    guard landed.contains(song.trackID) else { return true }
                    outcome.confirmedTrackIDs.insert(song.trackID)
                    log(level: .info, message: "NCBL 上报已入账确认",
                        detail: "trackID=\(song.trackID) 最近播放已出现")
                    return false
                }
            }
            guard !remaining.isEmpty else { return outcome }
            // A just-played song lands in recent plays
            // before the weekly ranking; check there
            // for the songs still unconfirmed.
            if let platform = PluginManager.shared.platform(for: .netease),
               let recents = try? await platform.recentSongs(limit: 30) {
                let landed = Set(recents.map(\.track.id))
                remaining = remaining.filter { song in
                    guard landed.contains(song.trackID) else { return true }
                    outcome.confirmedTrackIDs.insert(song.trackID)
                    log(level: .info, message: "NCBL 上报已入账确认",
                        detail: "trackID=\(song.trackID) 最近播放已出现")
                    return false
                }
            }
            guard !remaining.isEmpty else { return outcome }
        }
        for song in remaining { logUnconfirmed(song: song) }
        return outcome
    }

    /// Unconfirmed terminal line (build-164 wording):
    /// the ingest accepted the settle, the readback
    /// window simply has not shown it yet — delayed
    /// crediting is expected, the weekly settlement
    /// is the account of record.
    private static func logUnconfirmed(song: NeteaseNCBLSong) {
        log(level: .info, message: "NCBL 上报已接收，回读未确认（延迟入账待结算核对）",
            detail: "trackID=\(song.trackID) 最近播放暂未出现（终态：已接收）",
            importance: .normal)
    }

    private static func sessionKindLabel() -> String {
        UserDefaults.standard.string(forKey: "netease.loginChannel") ?? "legacy"
    }

    private static func log(level: DiagnosticLogStore.Level, message: String, detail: String,
                            importance: DiagnosticLogImportance? = nil) {
        DiagnosticLogStore.shared.append(
            level: level, category: "网易云时长", message: message,
            detail: detail, runCategory: .network, importance: importance)
    }
}

// MARK: - Context

/// Desktop device/account context for NCBL meta and cookies,
/// built from the client's desktop cookie pairs so meta, Cookie
/// header and the login session all describe the same PC client.
struct NeteaseNCBLContext {
    let pairs: [(key: String, value: String)]

    private func value(_ key: String) -> String {
        pairs.first(where: { $0.key == key })?.value ?? ""
    }

    var metaJSON: String {
        // Keys in the desktop client's meta order; JSON object key
        // order carries no meaning for the ingest parser.
        let object: [String: String] = [
            "JSESSIONID-WYYY": value("JSESSIONID-WYYY"),
            "MUSIC_U": value("MUSIC_U"),
            "NMTID": value("NMTID"),
            "WEVNSM": value("WEVNSM"),
            "WNMCID": value("WNMCID"),
            "__csrf": value("__csrf"),
            "_iuqxldmzr_": "33",
            "_ntes_nnid": value("_ntes_nnid"),
            "_ntes_nuid": value("_ntes_nuid"),
            "appver": value("appver"),
            "channel": value("channel"),
            "clientSign": value("clientSign"),
            "deviceId": value("deviceId"),
            "mode": value("mode"),
            "ntes_kaola_ad": "1",
            "os": value("os"),
            "osver": value("osver"),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    var cookieHeader: String {
        pairs.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }
}

// MARK: - Records

enum NeteaseNCBLRecords {
    static func record(time: Int, action: String, data: [String: Any]) -> String {
        let json: String
        if let raw = try? JSONSerialization.data(withJSONObject: data),
           let string = String(data: raw, encoding: .utf8) {
            json = string
        } else {
            json = "{}"
        }
        return "\(time)\u{01}\(action)\u{01}\(json)"
    }

    static func plv(song: NeteaseNCBLSong) -> [String: Any] {
        let now = Int(Date().timeIntervalSince1970 * 1_000)
        let version = NeteaseCookieJar.DesktopProfile.version
        let versionCode = NeteaseCookieJar.DesktopProfile.versionCode
        let addRefer = "[F:63][\(now)#933#\(version)#\(versionCode)#c9156c3][e][2][23][cell_pc_songlist_song:2|page_pc_songlist_songflow|page_mine_like_music][\(song.trackID):song:x:x|:::|\(song.sourceID):list::]"
        return [
            "mode": "circulation",
            "download": 0,
            "alg": "",
            "status": "front",
            "id": String(song.trackID),
            "bitrate": song.bitrateKbps,
            "type": "song",
            "is_listentogether": 0,
            "source": song.sourceName,
            "is_heart": 0,
            "resource_ratio": "",
            "resource_time": song.durationSeconds,
            "musiceffect_id": "",
            "app_mode": 2,
            "bitrate_level": song.level,
            "_addrefer": addRefer,
            "_multirefers": [
                "[F:26][s][18][_ai]",
                "[F:26][s][12][_ai]",
                "[F:63][\(now)#933#\(version)#\(versionCode)#c9156c3][e][2][8][cell_pc_main_tab_entrance:6|page_pc_main_tab][我喜欢的音乐:spm::|:::]",
                "[F:26][s][5][_ai]",
                "[F:26][s][0][_ai]",
            ],
            "vipType": song.vipType,
            "fee": song.fee,
            "file": 4,
            "rightSource": 0,
            "sourceId": String(song.sourceID),
            "sourcetype": "track",
            "libra_abt": "",
            "channel": NeteaseCookieJar.DesktopProfile.channel,
            "curStartChannel": "",
        ]
    }

    static func pld(
        song: NeteaseNCBLSong,
        playedSeconds: Int,
        interrupted: Bool
    ) -> [String: Any] {
        let now = Int(Date().timeIntervalSince1970 * 1_000)
        let version = NeteaseCookieJar.DesktopProfile.version
        let versionCode = NeteaseCookieJar.DesktopProfile.versionCode
        let played = max(0, min(playedSeconds, max(song.durationSeconds, 0)))
        let addRefer = "[F:63][\(now)#616#\(version)#\(versionCode)#c9156c3][e][2][92][btn_pc_cover_play|cell_pc_songlist_song:6|page_pc_songlist_songflow|page_mine_like_music][:::|\(song.trackID):song:x:x|:::|\(song.sourceID):list::]"
        return [
            "mode": "circulation",
            "download": 0,
            "alg": "",
            "status": "front",
            "id": String(song.trackID),
            "time": played,
            "type": "song",
            "is_listentogether": 0,
            "source": song.sourceName,
            "is_heart": 0,
            "realtime": played,
            "resource_ratio": "",
            "resource_time": song.durationSeconds,
            "musiceffect_id": "1001",
            "app_mode": 1,
            "lyriceffect": "default",
            "displayMode": "classic",
            "bitrate": song.bitrateKbps,
            "bitrate_level": song.level,
            "_addrefer": addRefer,
            "_multirefers": [
                "[F:26][s][87][_ai]",
                "[F:26][s][81][_ai]",
                "[F:26][s][75][_ai]",
                "[F:26][s][69][_ai]",
                "[F:26][s][63][_ai]",
            ],
            "vipType": song.vipType,
            "fee": song.fee,
            "file": 4,
            "rightSource": 0,
            "sourceId": String(song.sourceID),
            "sourcetype": "track",
            "end": interrupted ? "interrupt" : "playend",
            "libra_abt": "",
            "channel": NeteaseCookieJar.DesktopProfile.channel,
            "curStartChannel": "",
        ]
    }
}

// MARK: - Multipart / response

enum NeteaseNCBLMultipart {
    static func build(payload: Data) -> (boundary: String, fileName: String, body: Data) {
        let boundary = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let fileName = "op_\(Int.random(in: 10_000...99_999))_0_\(UInt32.random(in: 1...UInt32.max))"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: multipart/form-data\r\n\r\n".utf8))
        body.append(payload)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return (boundary, fileName, body)
    }
}

enum NeteaseNCBLResponse {
    static func isAccepted(data: Data, fileName: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        let code = (object["code"] as? NSNumber)?.intValue
        guard code == 200,
              let payload = object["data"] as? [String: Any],
              let files = payload["successfiles"] as? [Any] else {
            return false
        }
        return files.contains { ($0 as? String) == fileName }
    }
}

// MARK: - Crypto

enum NeteaseNCBLCrypto {
    private static let magic: [UInt8] = [0x4E, 0x43, 0x42, 0x4C] // "NCBL"
    private static let version: UInt32 = 3
    private static let headerFixedLength = 70
    private static let metaBlockType: UInt16 = 0x4343
    private static let maxFrameLength = 0x8000

    static func encrypt(meta: Data, body: Data) -> Data {
        var generator = SystemRandomNumberGenerator()
        var keyA = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        if keyA[0] >= 0xA3 { keyA[0] = 0xA2 }
        let keyB = rsaWrap(keyA: keyA)
        var uuid = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        uuid[6] = (uuid[6] & 0x0F) | 0x40
        uuid[8] = (uuid[8] & 0x3F) | 0x80
        let nonce = Array(uuid[0..<12])
        let counter = readUInt32LE(uuid, at: 12) >> 2
        let baseSeq = UInt32(UInt16.random(in: .min ... .max, using: &generator))

        let metaCipher = chacha20(key: keyB, counter: counter, nonce: nonce, data: [UInt8](meta))
        var metaBlock = Data()
        appendUInt16LE(metaBlockType, to: &metaBlock)
        appendUInt16LE(UInt16(metaCipher.count), to: &metaBlock)
        metaBlock.append(contentsOf: metaCipher)
        let headerLength = headerFixedLength + metaBlock.count

        let compressed = zstdRawFrame([UInt8](body))
        var trailing = Data()
        var seq = baseSeq
        var offset = 0
        while true {
            let end = min(offset + maxFrameLength, compressed.count)
            let slice = Array(compressed[offset..<end])
            let cipher = chacha20(key: keyA, counter: counter, nonce: nonce, data: slice)
            appendUInt16LE(UInt16(cipher.count), to: &trailing)
            appendUInt32LE(seq, to: &trailing)
            trailing.append(contentsOf: cipher)
            seq &+= 1
            if compressed.isEmpty { break }
            offset += maxFrameLength
            if offset >= compressed.count { break }
        }
        let frameCount = seq - baseSeq

        var header = Data(count: headerFixedLength)
        header.replaceSubrange(0..<4, with: magic)
        writeUInt32LE(version, into: &header, at: 4)
        writeUInt16LE(UInt16(headerLength), into: &header, at: 8)
        header.replaceSubrange(10..<26, with: uuid)
        header.replaceSubrange(26..<58, with: keyB)
        writeUInt32LE(baseSeq, into: &header, at: 58)
        writeUInt32LE(baseSeq + frameCount - 1, into: &header, at: 62)
        writeUInt32LE(UInt32(trailing.count), into: &header, at: 66)

        var payload = header
        payload.append(metaBlock)
        payload.append(trailing)
        return payload
    }

    // MARK: ChaCha20 (RFC 8439)

    static func chacha20(key: [UInt8], counter: UInt32, nonce: [UInt8], data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count)
        var offset = 0
        while offset < data.count {
            let keystream = chachaBlock(
                key: key, counter: counter &+ UInt32(offset >> 6), nonce: nonce)
            let end = min(offset + 64, data.count)
            for index in offset..<end {
                out[index] = data[index] ^ keystream[index - offset]
            }
            offset += 64
        }
        return out
    }

    private static func chachaBlock(key: [UInt8], counter: UInt32, nonce: [UInt8]) -> [UInt8] {
        var state: [UInt32] = [
            0x6170_7865, 0x3320_646E, 0x7962_2D32, 0x6B20_6574,
            readUInt32LE(key, at: 0), readUInt32LE(key, at: 4),
            readUInt32LE(key, at: 8), readUInt32LE(key, at: 12),
            readUInt32LE(key, at: 16), readUInt32LE(key, at: 20),
            readUInt32LE(key, at: 24), readUInt32LE(key, at: 28),
            counter,
            readUInt32LE(nonce, at: 0), readUInt32LE(nonce, at: 4),
            readUInt32LE(nonce, at: 8),
        ]
        var work = state
        for _ in 0..<10 {
            quarterRound(&work, 0, 4, 8, 12)
            quarterRound(&work, 1, 5, 9, 13)
            quarterRound(&work, 2, 6, 10, 14)
            quarterRound(&work, 3, 7, 11, 15)
            quarterRound(&work, 0, 5, 10, 15)
            quarterRound(&work, 1, 6, 11, 12)
            quarterRound(&work, 2, 7, 8, 13)
            quarterRound(&work, 3, 4, 9, 14)
        }
        var out = [UInt8]()
        out.reserveCapacity(64)
        for index in 0..<16 {
            let value = work[index] &+ state[index]
            out.append(UInt8(value & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
            out.append(UInt8((value >> 16) & 0xFF))
            out.append(UInt8((value >> 24) & 0xFF))
        }
        return out
    }

    private static func quarterRound(_ state: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        state[a] = state[a] &+ state[b]
        state[d] ^= state[a]
        state[d] = (state[d] << 16) | (state[d] >> 16)
        state[c] = state[c] &+ state[d]
        state[b] ^= state[c]
        state[b] = (state[b] << 12) | (state[b] >> 20)
        state[a] = state[a] &+ state[b]
        state[d] ^= state[a]
        state[d] = (state[d] << 8) | (state[d] >> 24)
        state[c] = state[c] &+ state[d]
        state[b] ^= state[c]
        state[b] = (state[b] << 7) | (state[b] >> 25)
    }

    // MARK: RSA-256 wrap

    /// NCBL wraps the per-file ChaCha key with raw RSA under a
    /// 256-bit modulus (factored long ago; the wrap is obfuscation,
    /// not security). Computed directly: `keyA^65537 mod N`,
    /// serialized as 32 big-endian bytes.
    static func rsaWrap(keyA: [UInt8]) -> [UInt8] {
        let modulus = BigUInt256(bytesBE: [
            0xFD, 0x90, 0xBD, 0x46, 0x6F, 0xF9, 0xBC, 0x8A,
            0x3F, 0xEC, 0x2F, 0xBC, 0xF2, 0x63, 0xB9, 0x0D,
            0x5C, 0x56, 0x48, 0x79, 0xFA, 0x5D, 0x7A, 0xAB,
            0x89, 0xB3, 0x1C, 0x1D, 0x5C, 0xB4, 0x13, 0x9D,
        ])
        let base = BigUInt256(bytesBE: keyA).modulo(modulus)
        let wrapped = base.powerModulo(exponent: 65_537, modulus: modulus)
        return wrapped.bytesBE(count: 32)
    }

    // MARK: Zstd raw-block frame

    /// A valid single-segment Zstd frame whose blocks are stored
    /// raw. The ingest side parses real Zstd frames; stored blocks
    /// need no compressor and cannot be rejected as a malformed
    /// stream (the earlier gzip fallback was received but never
    /// credited).
    static func zstdRawFrame(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD]
        // Frame_Header_Descriptor: FCS_Field_Size=2 (4 bytes),
        // Single_Segment_Flag=1 → no window descriptor follows.
        out.append(0xA0)
        appendUInt32LE(UInt32(data.count), to: &out)
        if data.isEmpty {
            appendBlockHeader(last: true, size: 0, to: &out)
            return out
        }
        var offset = 0
        while offset < data.count {
            let end = min(offset + 131_072, data.count)
            appendBlockHeader(last: end == data.count, size: end - offset, to: &out)
            out.append(contentsOf: data[offset..<end])
            offset = end
        }
        return out
    }

    private static func appendBlockHeader(last: Bool, size: Int, to out: inout [UInt8]) {
        // Block header: bit 0 last-block, bits 1–2 block type
        // (0 = raw), bits 3–23 block size.
        let header = UInt32(last ? 1 : 0) | (UInt32(size) << 3)
        out.append(UInt8(header & 0xFF))
        out.append(UInt8((header >> 8) & 0xFF))
        out.append(UInt8((header >> 16) & 0xFF))
    }

    // MARK: Byte helpers

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func appendUInt32LE(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8(value & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8((value >> 16) & 0xFF))
        bytes.append(UInt8((value >> 24) & 0xFF))
    }

    private static func writeUInt16LE(_ value: UInt16, into data: inout Data, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func writeUInt32LE(_ value: UInt32, into data: inout Data, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}

/// Minimal fixed-width 256-bit unsigned arithmetic for the RSA
/// wrap: schoolbook multiplication over 32-bit limbs with
/// long-division reduction. Only used at 256-bit scale, where
/// clarity beats speed.
struct BigUInt256: Equatable {
    /// Little-endian 32-bit limbs, always 8 (256 bits) wide after
    /// reduction; intermediate products use 16 limbs.
    private var limbs: [UInt32]

    init(bytesBE bytes: [UInt8]) {
        var value = [UInt32](repeating: 0, count: 8)
        for (index, byte) in bytes.reversed().enumerated() {
            value[index / 4] |= UInt32(byte) << UInt32((index % 4) * 8)
        }
        limbs = value
    }

    private init(limbs: [UInt32]) {
        self.limbs = limbs
    }

    func bytesBE(count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            let limb = limbs[index / 4]
            out[count - 1 - index] = UInt8((limb >> UInt32((index % 4) * 8)) & 0xFF)
        }
        return out
    }

    func powerModulo(exponent: UInt32, modulus: BigUInt256) -> BigUInt256 {
        var result = BigUInt256(limbs: [1, 0, 0, 0, 0, 0, 0, 0])
        var base = modulo(modulus)
        var exp = exponent
        while exp > 0 {
            if exp & 1 == 1 {
                result = result.multipliedModulo(by: base, modulus: modulus)
            }
            exp >>= 1
            if exp > 0 {
                base = base.multipliedModulo(by: base, modulus: modulus)
            }
        }
        return result
    }

    func multipliedModulo(by other: BigUInt256, modulus: BigUInt256) -> BigUInt256 {
        var product = [UInt32](repeating: 0, count: 16)
        for i in 0..<8 {
            var carry: UInt64 = 0
            for j in 0..<8 {
                let sum = UInt64(product[i + j])
                    + UInt64(limbs[i]) * UInt64(other.limbs[j]) + carry
                product[i + j] = UInt32(sum & 0xFFFF_FFFF)
                carry = sum >> 32
            }
            product[i + 8] = UInt32(carry)
        }
        return BigUInt256.reduce(product, modulus: modulus)
    }

    func modulo(_ modulus: BigUInt256) -> BigUInt256 {
        BigUInt256.reduce(limbs + [UInt32](repeating: 0, count: 8), modulus: modulus)
    }

    /// Long division of a 16-limb value by the 8-limb modulus,
    /// returning the 8-limb remainder. Bit-serial: 512 iterations
    /// of compare/subtract, trivial at this scale.
    private static func reduce(_ value: [UInt32], modulus: BigUInt256) -> BigUInt256 {
        var remainder = [UInt32](repeating: 0, count: 9)
        let modulusLimbs = modulus.limbs + [0]
        for bit in stride(from: 511, through: 0, by: -1) {
            // remainder <<= 1
            var carry: UInt32 = 0
            for i in 0..<9 {
                let next = remainder[i] >> 31
                remainder[i] = (remainder[i] << 1) | carry
                carry = next
            }
            if (value[bit / 32] >> UInt32(bit % 32)) & 1 == 1 {
                remainder[0] |= 1
            }
            if !isLess(remainder, modulusLimbs) {
                subtract(&remainder, modulusLimbs)
            }
        }
        return BigUInt256(limbs: Array(remainder[0..<8]))
    }

    private static func isLess(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        for i in stride(from: 8, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] < b[i] }
        }
        return false
    }

    private static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: Int64 = 0
        for i in 0..<9 {
            let diff = Int64(a[i]) - Int64(b[i]) - borrow
            if diff < 0 {
                a[i] = UInt32(diff + 0x1_0000_0000)
                borrow = 1
            } else {
                a[i] = UInt32(diff)
                borrow = 0
            }
        }
    }
}

#if os(iOS)
import CommonCrypto
import CryptoKit
import Foundation
import JavaScriptCore
import os.log
import Security
import UIKit

/// Ported from Coda 0.1.7 `LXScriptRuntime.swift` (host management:
/// one resident JSContext per script, queue-confined evaluation,
/// ephemeral cookie-free session, native crypto for `lx.utils`,
/// init/call timeouts). Bridge keys are namespaced `__cyanic_*`
/// to pair with the ported `LXHostPreload`.
///
/// Cyanic extension (Coda asks scripts for playback addresses
/// only): the LX `lyric` action. A script that declares `lyric`
/// for a platform in its `inited` sources can be asked for that
/// song's lyrics through `lyric(platform:musicInfo:)`; the answer
/// is normalized by `LXHostPreload` to the LX lyric fields
/// (`lyric` / `tlyric` / `rlyric` / `lxlyric`, plus a `yrc` /
/// `url` passthrough). Scripts that declare no lyric action are
/// never asked.
///
// MARK: - JS timer background throttle (fix203)

/// Cached foreground/background flag for JS timer throttling
/// (fix203), shared by the LX and plugin runtimes. JS queues
/// must not read `UIApplication` state directly, so lifecycle
/// notifications maintain this flag and timer scheduling
/// consults it: in the background idle JS timers get an
/// effective floor (fix222 §3.1-6, was 1 s; fix249:
/// one-shot 5 s, repeating interval re-arms 15 s) —
/// callers
/// lift the floor while a host
/// resolve call is in flight — while foreground
/// scheduling is byte-for-byte unchanged.
/// The flag flips on `didEnterBackground` /
/// `willEnterForeground`, mirroring PlayerService's
/// background definition (`applicationState == .background`);
/// brief inactive states (Control Center, call banner) keep
/// full-rate timers.
final class JSAppActivityMonitor: @unchecked Sendable {
    static let shared = JSAppActivityMonitor()

    private let inBackground = OSAllocatedUnfairLock(initialState: false)

    private init() {
        let flag = inBackground
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { _ in
            flag.withLock { $0 = true }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { _ in
            flag.withLock { $0 = false }
        }
        // fix249: the initial value must not depend on
        // which thread first touches the singleton. The
        // observers above are registered first so no
        // transition is missed; off the main thread the
        // current state is re-read on the main queue
        // (live read at execution time, so a lifecycle
        // notification delivered in between cannot leave
        // a stale value behind — both run on the main
        // queue and the read reflects the state then).
        // Before this, a first touch off-main while
        // already backgrounded left the flag false for
        // the whole background stint.
        if Thread.isMainThread {
            inBackground.withLock { $0 = UIApplication.shared.applicationState == .background }
        } else {
            DispatchQueue.main.async {
                flag.withLock { $0 = UIApplication.shared.applicationState == .background }
            }
        }
    }

    var isInBackground: Bool { inBackground.withLock { $0 } }

    /// Effective timer delay in milliseconds after the
    /// background floor. Callers apply their own delay caps
    /// first; the floor never exceeds them.
    func throttledDelayMilliseconds(_ delay: Double,
                                    repeating: Bool = false) -> Double {
        // fix222 §3.1-6：后台非解析期下限 1s→5s。
        // 解析期豁免在调用方（host call 在飞时不走
        // 本函数），播放底线不受影响。
        // fix249：后台空闲 interval（repeating）下限
        // 抬到 15 s——心跳/轮询类 interval 是空闲唤醒
        // 大头，one-shot 仍 5 s；前台 interval 不加
        // 后台下限。插件运行时不传 repeating，口径
        // 不变。
        // fix241 热降载扩面：空闲下限随热分档抬高
        // （fair 2 s / 受限 5 s / critical 10 s），
        // 与后台下限取较大值；前台发热时空闲
        // 脚本心跳同样被压。
        let backgroundFloor: Double = isInBackground
            ? (repeating ? 15_000 : 5000)
            : 0
        let floor = max(
            backgroundFloor,
            PowerConstraintPolicy.tierNow
                .idleJSTimerFloorMilliseconds)
        return max(delay, floor)
    }
}

/// Runs one imported LX Music custom-source script in its own JavaScript
/// context. The script only sees `globalThis.lx` from `LXHostPreload`; network
/// access goes through an ephemeral, cookie-free session owned here.
///
/// All JavaScript runs on `queue`, so the context is never touched from two
/// threads at once.
final class LXScriptRuntime: @unchecked Sendable {
    /// Platform code (`wy`, `tx`, `kg`, `kw`, `mg`) → the quality tokens the
    /// script declares for `musicUrl`.
    typealias Capabilities = [String: [String]]

    struct UpdateNotice: Sendable, Equatable {
        let log: String
        let url: URL?
    }

    enum RuntimeError: LocalizedError {
        case unavailable
        case script(String)
        case initTimedOut
        case requestTimedOut
        case notLoaded

        var errorDescription: String? {
            switch self {
            case .unavailable: return String(localized: "无法创建脚本运行环境")
            case .script(let message): return message
            case .initTimedOut: return String(localized: "脚本未在限定时间内完成初始化")
            case .requestTimedOut: return String(localized: "音源请求超时")
            case .notLoaded: return String(localized: "音源脚本未加载")
            }
        }
    }

    static let initTimeout: TimeInterval = 12
    /// Scripts try their servers one after another, each with its own
    /// timeout (often 10 seconds), so a working one can answer after 15.
    static let callTimeout: TimeInterval = 20
    private static let log = Logger(subsystem: "cyanic.custom-source", category: "runtime")
    private static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    let name: String
    var onUpdateNotice: (@Sendable (UpdateNotice) -> Void)?

    private let queue = DispatchQueue(label: "cyanic.custom-source")
    private let session: URLSession
    private let key = UUID().uuidString
    private var context: JSContext?
    private var initContinuation: CheckedContinuation<Capabilities, Error>?
    private var calls: [String: CheckedContinuation<String, Error>] = [:]
    private var lyricCalls: [String: CheckedContinuation<[String: String], Error>] = [:]
    /// Platforms whose `inited` source declares the `lyric` action.
    /// Written on `queue` at init; read through `queue.sync`.
    private var lyricPlatforms: Set<String> = []
    private var tasks: [String: URLSessionTask] = [:]
    private var isClosed = false
    /// Native timers currently scheduled (fix203 runaway
    /// brake; fix249 true cancellation). Queue-confined:
    /// the setTimeout/cancelTimeout host blocks and the
    /// fire closures all run on `queue`. Each entry
    /// carries a generation token: a fire closure whose
    /// token no longer matches the registry (cancelled,
    /// superseded by a re-arm, or closed) returns
    /// without counting or calling into JS.
    private struct TimerEntry {
        let item: DispatchWorkItem
        let generation: Int
    }
    private var timerEntries: [Int: TimerEntry] = [:]
    private var nextTimerGeneration = 0
    private var timerBrakeLogged = false
    /// Pending-timer brake threshold: far beyond any real
    /// script's usage (the 2026-12-21 audit measured ~990
    /// JS timer fires/hour across both runtimes). Past it,
    /// new timers are floored to 1 s instead of dropped —
    /// a dropped timer would hang the script's promise
    /// until the host call timeout and fail resolution.
    private static let pendingTimerBrakeThreshold = 256

    init(name: String) {
        self.name = name
        // Register the lifecycle observers while the app is
        // in the foreground (runtimes are created at host
        // setup), so the first background timer already
        // sees the right flag.
        _ = JSAppActivityMonitor.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Evaluates the script and waits for its `inited` event.
    func load(script: String, info: [String: String]) async throws -> Capabilities {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Capabilities, Error>) in
            queue.async { [self] in
                guard let context = JSContext(virtualMachine: JSVirtualMachine()) else {
                    continuation.resume(throwing: RuntimeError.unavailable)
                    return
                }
                context.name = "Cyanic custom source: \(name)"
                context.exceptionHandler = { [name, weak context] _, exception in
                    // Keep it readable through `context.exception`, like the default handler.
                    context?.exception = exception
                    Self.log.error("script=\(name, privacy: .public) exception=\(exception?.toString() ?? "", privacy: .public)")
                }
                self.context = context
                initContinuation = continuation
                installHost(in: context)
                context.evaluateScript(LXHostPreload.script)
                context.objectForKeyedSubscript("__cyanic_setup__")?.call(withArguments: [key, info])
                if let error = takeException(context) {
                    finishInit(.failure(RuntimeError.script(String(localized: "运行环境初始化失败：\(error)"))))
                    return
                }
                context.evaluateScript(script)
                if let error = takeException(context) {
                    finishInit(.failure(RuntimeError.script(String(localized: "脚本错误：\(error)"))))
                    return
                }
                queue.asyncAfter(deadline: .now() + Self.initTimeout) { [weak self] in
                    self?.finishInit(.failure(RuntimeError.initTimedOut))
                }
            }
        }
    }

    /// Asks the script for a playable URL.
    func musicURL(platform: String, quality: String, musicInfo: [String: Any]) async throws -> String {
        let id = UUID().uuidString
        let payload: [String: Any] = [
            "id": id, "source": platform, "action": "musicUrl",
            "info": ["type": quality, "musicInfo": musicInfo],
        ]
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                queue.async { [self] in
                    guard context != nil, !isClosed else {
                        continuation.resume(throwing: RuntimeError.notLoaded)
                        return
                    }
                    calls[id] = continuation
                    callJS("call", payload)
                    queue.asyncAfter(deadline: .now() + Self.callTimeout) { [weak self] in
                        self?.finishCall(id, .failure(RuntimeError.requestTimedOut))
                    }
                }
            }
        } onCancel: {
            queue.async { [weak self] in self?.finishCall(id, .failure(CancellationError())) }
        }
    }

    /// Whether the loaded script declares the `lyric` action for
    /// `platform`. False before the script's `inited` lands.
    func supportsLyric(platform: String) -> Bool {
        queue.sync { lyricPlatforms.contains(platform) }
    }

    /// Every platform the loaded script declares `lyric` for.
    func lyricPlatformsSnapshot() -> Set<String> {
        queue.sync { lyricPlatforms }
    }

    /// Asks the script for a song's lyrics (LX `lyric` action).
    /// Returns the normalized lyric fields; throws when the script
    /// does not declare `lyric` for the platform.
    func lyric(platform: String, musicInfo: [String: Any]) async throws -> [String: String] {
        guard supportsLyric(platform: platform) else {
            throw RuntimeError.script(String(localized: "脚本没有声明歌词接口"))
        }
        let id = UUID().uuidString
        let payload: [String: Any] = [
            "id": id, "source": platform, "action": "lyric",
            "info": ["type": "lyric", "musicInfo": musicInfo],
        ]
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: String], Error>) in
                queue.async { [self] in
                    guard context != nil, !isClosed else {
                        continuation.resume(throwing: RuntimeError.notLoaded)
                        return
                    }
                    lyricCalls[id] = continuation
                    callJS("call", payload)
                    queue.asyncAfter(deadline: .now() + Self.callTimeout) { [weak self] in
                        self?.finishLyricCall(id, .failure(RuntimeError.requestTimedOut))
                    }
                }
            }
        } onCancel: {
            queue.async { [weak self] in self?.finishLyricCall(id, .failure(CancellationError())) }
        }
    }

    /// Stops every request and releases the context.
    func close() {
        queue.async { [self] in
            isClosed = true
            // fix249: cancel every pending JS timer for
            // real; a fire closure already dequeued sees
            // isClosed / a missing registry entry and
            // neither counts nor calls into JS.
            for entry in timerEntries.values { entry.item.cancel() }
            timerEntries.removeAll()
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
            finishInit(.failure(RuntimeError.notLoaded))
            for id in Array(calls.keys) { finishCall(id, .failure(RuntimeError.notLoaded)) }
            for id in Array(lyricCalls.keys) { finishLyricCall(id, .failure(RuntimeError.notLoaded)) }
            context = nil
        }
    }

    // MARK: - Queue-confined helpers

    private func finishInit(_ result: Result<Capabilities, Error>) {
        guard let continuation = initContinuation else { return }
        initContinuation = nil
        if case .failure = result {
            context = nil
            lyricPlatforms = []
        }
        continuation.resume(with: result)
    }

    private func finishCall(_ id: String, _ result: Result<String, Error>) {
        calls.removeValue(forKey: id)?.resume(with: result)
    }

    private func finishLyricCall(_ id: String, _ result: Result<[String: String], Error>) {
        lyricCalls.removeValue(forKey: id)?.resume(with: result)
    }

    private func takeException(_ context: JSContext) -> String? {
        guard let exception = context.exception else { return nil }
        context.exception = nil
        return exception.toString()
    }

    private func callJS(_ action: String, _ payload: Any) {
        guard let context, !isClosed,
              let function = context.objectForKeyedSubscript("__cyanic_native__"), !function.isUndefined,
              let json = Self.json(payload) else { return }
        function.call(withArguments: [key, action, json])
        if let error = takeException(context) {
            Self.log.error("script=\(self.name, privacy: .public) callback=\(action, privacy: .public) error=\(error, privacy: .public)")
        }
    }

    private static func json(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Host functions

    private func installHost(in context: JSContext) {
        let consoleLog: @convention(block) () -> Void = { [name] in
            let message = (JSContext.currentArguments() ?? []).compactMap { ($0 as? JSValue)?.toString() }.joined(separator: " ")
            Self.log.debug("script=\(name, privacy: .public) \(message, privacy: .public)")
        }
        let console = JSValue(newObjectIn: context)
        for level in ["log", "info", "warn", "error", "debug"] {
            console?.setObject(consoleLog, forKeyedSubscript: level as NSString)
        }
        context.setObject(console, forKeyedSubscript: "console" as NSString)

        let host = JSValue(newObjectIn: context)
        let call: @convention(block) (String, String, String) -> Void = { [weak self] key, action, payload in
            guard let self, key == self.key else { return }
            self.handle(action, payload)
        }
        let setTimeout: @convention(block) (String, Int, Double, Bool) -> Void = { [weak self] key, id, delay, repeating in
            guard let self, key == self.key, !self.isClosed else { return }
            // fix203/222: background idle timers get an
            // effective floor (fix249: one-shot 5 s,
            // interval re-arms 15 s — the preload passes
            // the repeat flag through this same host
            // call); foreground scheduling is unchanged.
            // The floor lifts while a host call is in
            // flight (resolve or lyric request, init
            // included): the audit's recommendation was
            // background throttling outside resolve
            // periods, so a timer-paced resolve keeps
            // its native latency and only idle timers
            // slow down. The 600 s cap and the
            // JSTimerFire counter stay.
            let clamped = min(max(0, delay), 600_000)
            let resolving = !self.calls.isEmpty
                || !self.lyricCalls.isEmpty
                || self.initContinuation != nil
            var effective = resolving
                ? clamped
                : JSAppActivityMonitor.shared
                    .throttledDelayMilliseconds(clamped,
                                                repeating: repeating)
            if self.timerEntries.count >= Self.pendingTimerBrakeThreshold {
                effective = max(effective, 1000)
                if !self.timerBrakeLogged {
                    self.timerBrakeLogged = true
                    Self.log.warning("script=\(self.name, privacy: .public) pending JS timers over brake threshold \(Self.pendingTimerBrakeThreshold); new timers floored to 1s")
                }
            }
            // fix249: register the work item so
            // clearTimeout/clearInterval can cancel it
            // for real. A same-id entry can only be a
            // stale arm (ids are monotonic in the
            // preload); cancel it before replacing.
            self.timerEntries.removeValue(forKey: id)?.item.cancel()
            self.nextTimerGeneration += 1
            let generation = self.nextTimerGeneration
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.isClosed,
                      self.timerEntries[id]?.generation == generation
                else { return }
                self.timerEntries.removeValue(forKey: id)
                EnergyDiagnostics.shared.noteJSTimerFire(.lx)
                self.callJS("timer", id)
            }
            self.timerEntries[id] = TimerEntry(item: item,
                                               generation: generation)
            self.queue.asyncAfter(deadline: .now() + .milliseconds(Int(effective)),
                                  execute: item)
        }
        let cancelTimeout: @convention(block) (String, Int) -> Void = { [weak self] key, id in
            guard let self, key == self.key else { return }
            // fix249: true cancellation — the pending
            // work item is cancelled and dropped from
            // the registry, so it never fires, never
            // counts, and no longer inflates the brake
            // count. Unknown ids are a no-op, matching
            // clearTimeout semantics.
            self.timerEntries.removeValue(forKey: id)?.item.cancel()
        }
        let md5: @convention(block) (String) -> String = { text in
            Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let aes: @convention(block) (String, String, String, String) -> String? = { data, key, iv, mode in
            Self.aesEncrypt(data: data, key: key, iv: iv, mode: mode)
        }
        let rsa: @convention(block) (String, String) -> String? = { data, key in
            Self.rsaEncrypt(data: data, publicKey: key)
        }
        host?.setObject(call, forKeyedSubscript: "call" as NSString)
        host?.setObject(setTimeout, forKeyedSubscript: "setTimeout" as NSString)
        host?.setObject(cancelTimeout, forKeyedSubscript: "cancelTimeout" as NSString)
        host?.setObject(md5, forKeyedSubscript: "md5" as NSString)
        host?.setObject(aes, forKeyedSubscript: "aesEncrypt" as NSString)
        host?.setObject(rsa, forKeyedSubscript: "rsaEncrypt" as NSString)
        context.setObject(host, forKeyedSubscript: "__cyanic_host__" as NSString)
    }

    private func handle(_ action: String, _ payload: String) {
        let object = payload.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
        let data = object as? [String: Any] ?? [:]
        switch action {
        case "inited":
            let sources = data["sources"] as? [String: Any] ?? [:]
            var capabilities: Capabilities = [:]
            var lyricPlatforms: Set<String> = []
            for (platform, value) in sources {
                guard let value = value as? [String: Any] else { continue }
                let actions = value["actions"] as? [String] ?? []
                if actions.contains("musicUrl") {
                    capabilities[platform] = value["qualitys"] as? [String] ?? []
                }
                if actions.contains("lyric") {
                    lyricPlatforms.insert(platform)
                }
            }
            self.lyricPlatforms = lyricPlatforms
            finishInit(.success(capabilities))
        case "reply":
            guard let id = data["id"] as? String else { return }
            if data["ok"] as? Bool == true, let lyric = data["lyric"] as? [String: Any] {
                var fields: [String: String] = [:]
                for (key, value) in lyric {
                    if let text = value as? String { fields[key] = text }
                }
                finishLyricCall(id, .success(fields))
            } else if data["ok"] as? Bool == true, let url = data["url"] as? String {
                finishCall(id, .success(url))
            } else if lyricCalls[id] != nil {
                finishLyricCall(id, .failure(RuntimeError.script(data["error"] as? String ?? String(localized: "音源没有返回歌词"))))
            } else {
                finishCall(id, .failure(RuntimeError.script(data["error"] as? String ?? String(localized: "音源没有返回有效地址"))))
            }
        case "request":
            perform(data)
        case "cancel":
            if let id = data["id"] as? String { tasks.removeValue(forKey: id)?.cancel() }
        case "updateAlert":
            let notice = UpdateNotice(log: data["log"] as? String ?? "",
                                      url: (data["updateUrl"] as? String).flatMap(URL.init(string:)))
            onUpdateNotice?(notice)
        default:
            break
        }
    }

    private func perform(_ data: [String: Any]) {
        guard let id = data["id"] as? String else { return }
        guard let address = data["url"] as? String, let url = Self.url(address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            callJS("response", ["id": id, "error": "Invalid URL"])
            return
        }
        var request = URLRequest(url: url)
        let method = (data["method"] as? String ?? "GET").uppercased()
        request.httpMethod = method
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let timeout = data["timeout"] as? Double, timeout > 0 { request.timeoutInterval = min(timeout / 1000, 60) }
        for (field, value) in data["headers"] as? [String: Any] ?? [:] where !(value is NSNull) {
            request.setValue(String(describing: value), forHTTPHeaderField: field)
        }
        if let body = data["body"], !(body is NSNull) {
            if let text = body as? String {
                request.httpBody = Data(text.utf8)
            } else if JSONSerialization.isValidJSONObject(body) {
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            }
        } else if let form = (data["form"] as? [String: Any]) ?? (data["formData"] as? [String: Any]) {
            request.httpBody = Data(Self.formEncoded(form).utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        } else if let form = data["formData"] as? String {
            request.httpBody = Data(form.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        let binary = data["binary"] as? Bool == true
        // fix222 面 C：LX 脚本 HTTP 归 other 桶（解析
        // 探针流量，非插件系统 API；新 API 一次记
        // 请求/字节/失败，不再叠加 noteNetwork*）。
        let requestBodyBytes = Int64(request.httpBody?.count ?? 0)
        let task = session.dataTask(with: request) { [weak self] body, response, error in
            BatteryUsageStore.shared.recordNetwork(
                bucket: .other,
                bytesIn: Int64(body?.count ?? 0),
                bytesOut: requestBodyBytes,
                failed: error != nil)
            self?.queue.async { [weak self] in
                guard let self, self.tasks.removeValue(forKey: id) != nil else { return }
                if let error {
                    self.callJS("response", ["id": id, "error": error.localizedDescription])
                    return
                }
                let http = response as? HTTPURLResponse
                let body = body ?? Data()
                var payload: [String: Any] = [
                    "statusCode": http?.statusCode ?? 0,
                    "statusMessage": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 0),
                    "headers": (http?.allHeaderFields ?? [:]).reduce(into: [String: String]()) {
                        $0[String(describing: $1.key).lowercased()] = String(describing: $1.value)
                    },
                ]
                if binary {
                    payload["bodyBase64"] = body.base64EncodedString()
                } else {
                    // Parsed by the script's own engine, like LX: numbers and key
                    // order survive unchanged.
                    payload["body"] = String(data: body, encoding: .utf8) ?? String(decoding: body, as: UTF8.self)
                }
                self.callJS("response", ["id": id, "response": payload])
            }
        }
        tasks[id] = task
        task.resume()
    }

    /// Scripts build addresses with unescaped spaces or Chinese names; `URL(string:)`
    /// rejects those before iOS 17.
    static func url(_ address: String) -> URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "%:/?#[]@!$&'()*+,;=-._~").union(.init(charactersIn: "A"..."Z"))
            .union(.init(charactersIn: "a"..."z")).union(.init(charactersIn: "0"..."9"))
        return text.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(URL.init(string:))
    }

    private static func formEncoded(_ form: [String: Any]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.map { key, value in
            let name = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let text = String(describing: value).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(name)=\(text)"
        }.joined(separator: "&")
    }

    // MARK: - Crypto for lx.utils

    /// `aes-128-cbc` uses PKCS#7 padding; `aes-128-ecb` uses none, like LX.
    static func aesEncrypt(data: String, key: String, iv: String, mode: String) -> String? {
        guard let input = Data(base64Encoded: data), let keyData = Data(base64Encoded: key) else { return nil }
        let isCBC = mode.lowercased().contains("cbc")
        let ivData = isCBC ? (Data(base64Encoded: iv) ?? Data(count: kCCBlockSizeAES128)) : Data()
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var written = 0
        let options = CCOptions(isCBC ? kCCOptionPKCS7Padding : kCCOptionECBMode)
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inBytes in
                keyData.withUnsafeBytes { keyBytes in
                    ivData.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), options,
                                keyBytes.baseAddress, keyData.count, isCBC ? ivBytes.baseAddress : nil,
                                inBytes.baseAddress, input.count, out.baseAddress, outputCapacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(written).base64EncodedString()
    }

    /// Raw (no padding) RSA with a PEM or bare Base64 public key, like LX.
    static func rsaEncrypt(data: String, publicKey: String) -> String? {
        let body = publicKey
            .replacingOccurrences(of: "-----BEGIN PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END PUBLIC KEY-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines).joined()
        guard let input = Data(base64Encoded: data), var der = Data(base64Encoded: body) else { return nil }
        der = stripSubjectPublicKeyInfo(der)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil) else { return nil }
        let blockSize = SecKeyGetBlockSize(key)
        var padded = Data(count: max(0, blockSize - input.count))
        padded.append(input.suffix(blockSize))
        guard let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, padded as CFData, nil) else { return nil }
        return (encrypted as Data).base64EncodedString()
    }

    /// SecKey wants PKCS#1; PEM public keys are usually X.509 SubjectPublicKeyInfo.
    private static func stripSubjectPublicKeyInfo(_ der: Data) -> Data {
        let bytes = [UInt8](der)
        // The SPKI header for RSA ends with the BIT STRING tag 0x03, length, 0x00.
        let rsaOID: [UInt8] = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
        guard let oidRange = bytes.firstRange(of: rsaOID) else { return der }
        var index = oidRange.upperBound
        while index < bytes.count, bytes[index] != 0x03 { index += 1 }
        guard index + 1 < bytes.count else { return der }
        index += 1
        if bytes[index] & 0x80 != 0 { index += Int(bytes[index] & 0x7f) }
        index += 2 // length byte and the unused-bits byte
        return index < bytes.count ? Data(bytes[index...]) : der
    }
}
#endif

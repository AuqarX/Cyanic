import CoreImage.CIFilterBuiltins
import SwiftUI

// MARK: - 登录路由（阶段 3 批次 F）
//
// 插件 enabled 全接管时，账号面的登录/登出改走插件 auth 流；
// 否则回退内置 LoginSheet / QQMusicLoginSheet。判定每次现查
// PluginManager（enabled 才非 nil），不缓存平台实例：插件停用、
// 崩溃跳过或卸载后判定自动回退内置。

/// 插件登录的呈现目标：`.sheet(item:)` 的 item。
struct PluginLoginTarget: Identifiable, Hashable {
    let provider: MusicProvider

    var id: String { provider.rawValue }
}

@MainActor
enum PluginLoginRouting {
    /// 该平台当前是否由插件全接管（enabled 且平台已注册）。
    static func isPluginManaged(_ provider: MusicProvider) -> Bool {
        PluginManager.shared.platform(for: provider) != nil
    }

    /// 目录平台对应的插件平台 id；非账号平台（聚合/酷狗/酷我）为 nil。
    static func provider(for platform: LXCatalogPlatform) -> MusicProvider? {
        switch platform {
        case .wy: return .netease
        case .tx: return .qq
        case .aggregate, .kg, .kw: return nil
        }
    }

    static func isPluginManaged(_ platform: LXCatalogPlatform) -> Bool {
        guard let provider = provider(for: platform) else { return false }
        return isPluginManaged(provider)
    }

    /// 插件接管时返回登录呈现目标，否则 nil（调用方走内置登录页）。
    static func target(for provider: MusicProvider) -> PluginLoginTarget? {
        isPluginManaged(provider) ? PluginLoginTarget(provider: provider) : nil
    }

    static func target(for platform: LXCatalogPlatform) -> PluginLoginTarget? {
        guard let provider = provider(for: platform) else { return nil }
        return target(for: provider)
    }

    /// `.sheet(item:)` 的内容：插件登录页。
    @ViewBuilder
    static func sheetContent(for target: PluginLoginTarget, onSignedIn: @escaping () -> Void = {}) -> some View {
        PluginLoginSheet(provider: target.provider, onSignedIn: onSignedIn)
    }

    /// 插件接管时的登出：插件 revoke/clear + 同步清内置存储，
    /// 经批次 A 的 PluginAccountBridge 统一入口（防回退复活）。
    static func signOut(provider: MusicProvider) async {
        await PluginAccountBridge.signOut(provider: provider)
    }
}

// MARK: - 插件登录页

/// 插件平台的登录页：按插件注册的 auth 能力呈现扫码 / 短信 /
/// 网页三路（无某能力不显示对应入口）。页面存活期保留
/// `PluginInterface.registerSignIn` token，插件的网页会话与
/// 插件页因此叠在本页之上呈现；关闭时取消进行中的扫码与
/// 登录。登录成功经 PluginAccountBridge 回写内置存储并刷新
/// 账号门面（批次 A/D 契约），随后关闭本页。
struct PluginLoginSheet: View {
    let provider: MusicProvider
    var onSignedIn: () -> Void = {}

    private enum Mode: String, CaseIterable, Identifiable {
        case qr = "扫码登录"
        case sms = "手机验证码"
        case web = "网页登录"

        var id: String { rawValue }
    }

    private enum Phase: Equatable {
        case loading
        case waiting
        case scanned
        case expired
        case finishing
        case failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var pluginInterface = PluginInterface.shared

    /// 打开时现查的平台；nil 表示插件已不在接管状态。
    @State private var platform: ScriptPlatform?
    /// prepare 已跑过（区分首帧未查与查无平台）。
    @State private var prepared = false
    /// 登录进行中标记：保留至页面关闭，释放即结束。
    @State private var signInToken: PluginSignInToken?
    @State private var mode: Mode = .qr
    @State private var availableModes: [Mode] = []
    @State private var phase: Phase = .loading
    /// 登录已成功收尾：关闭时不再发取消。
    @State private var finished = false

    // 扫码
    @State private var qrChannelID: String?
    @State private var qrKey: String?
    @State private var qrImage: PlatformImage?
    @State private var qrPrompt: String?
    @State private var pollTask: Task<Void, Never>?

    // 短信
    @State private var phone = ""
    @State private var code = ""
    @State private var smsCooldown = 0
    @State private var smsSending = false
    @State private var smsLoggingIn = false
    @State private var smsMessage: String?
    @State private var smsRiskBlocked = false
    @State private var cooldownTask: Task<Void, Never>?

    // 网页
    @State private var webLoggingIn = false
    @State private var webTask: Task<Void, Never>?

    private var platformName: String {
        platform?.descriptor.name ?? provider.rawValue
    }

    private var qrChannels: [(id: String, name: String, prompt: String?, singleDeviceHint: String?)] {
        platform?.descriptor.qrChannels ?? []
    }

    private var selectedChannel: (id: String, name: String, prompt: String?, singleDeviceHint: String?)? {
        qrChannels.first { $0.id == qrChannelID } ?? qrChannels.first
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: Theme.Spacing.section) {
                header

                if !prepared {
                    ProgressView()
                        .padding(.top, Theme.Spacing.section)
                } else if platform == nil {
                    unavailableSection
                } else if availableModes.isEmpty {
                    noMethodSection
                } else {
                    switch mode {
                    case .qr:
                        qrSection
                    case .sms:
                        smsSection
                    case .web:
                        webSection
                    }
                }

                Spacer(minLength: Theme.Spacing.none)

                Button("取消") { dismiss() }
                    .buttonStyle(.plain)
                    .font(AppFont.font(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, Theme.Spacing.section)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("登录\(platformName)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            // 登录进行中插件打开的网页会话与插件页叠在本页呈现
            // （PluginInterfaceHost 只承接非登录场景的那一份）。
            .sheet(item: Binding(
                get: { pluginInterface.webSession.flatMap { $0.isOverSignIn ? $0 : nil } },
                set: { if $0 == nil, pluginInterface.webSession?.isOverSignIn == true { pluginInterface.webSession?.cancel() } }
            )) { session in
                PluginWebSessionView(session: session)
                    .interactiveDismissDisabled()
            }
        }
        .presentationDetents([.large])
        .onAppear { prepare() }
        .onDisappear { tearDown() }
        // 从平台 App 扫码回来（单设备流程）：轮询若已在后台
        // 断掉，回到前台时续上，与内置 LoginSheet 同口径。
        .onChange(of: scenePhase) { _ in
            guard scenePhase == .active, mode == .qr, !finished else { return }
            if case .failed = phase { startQRLogin(reusingKey: true) }
            else if pollTask == nil || pollTask?.isCancelled == true { startQRLogin(reusingKey: true) }
        }
        .onChange(of: mode) { _ in
            guard !finished else { return }
            if mode == .qr, case .failed = phase { startQRLogin(reusingKey: true) }
        }
        // 插件页 sheet 挂外层节点，与内层网页会话 sheet 分层，
        // 两者同层会互相顶掉呈现。
        .sheet(item: Binding(
            get: { pluginInterface.page },
            set: { if $0 == nil { pluginInterface.page?.dismiss() } }
        )) { page in
            PluginWebPageView(page: page)
                .interactiveDismissDisabled()
        }
    }

    // MARK: - 头部与空态

    private var header: some View {
        VStack(spacing: Theme.Spacing.sm) {
            Text("登录\(platformName)")
                .font(AppFont.font(.title3, weight: .semibold))
            if availableModes.count > 1 {
                Picker("", selection: $mode) {
                    ForEach(availableModes) { mode in
                        Text(LocalizedStringKey(mode.rawValue)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)
                .padding(.top, Theme.Spacing.sm)
            }
        }
        .padding(.top, Theme.Spacing.wide)
    }

    private var unavailableSection: some View {
        VStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("插件平台当前不可用")
                .font(AppFont.font(.subheadline, weight: .semibold))
            Text("该平台的插件未启用或已停止运行，请返回后使用内置登录。")
                .font(AppFont.font(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.wide)
        }
        .padding(.top, Theme.Spacing.section)
    }

    private var noMethodSection: some View {
        VStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("该插件未提供登录方式")
                .font(AppFont.font(.subheadline, weight: .semibold))
            Text("插件没有注册扫码、短信或网页登录，无法在此登录。")
                .font(AppFont.font(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.wide)
        }
        .padding(.top, Theme.Spacing.section)
    }

    // MARK: - 扫码

    private var qrSection: some View {
        VStack(spacing: Theme.Spacing.section) {
            Text(qrPrompt ?? selectedChannel?.prompt ?? "使用\(platformName) App 扫码登录")
                .font(AppFont.font(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.wide)

            if qrChannels.count > 1 {
                Picker("", selection: Binding(
                    get: { qrChannelID ?? qrChannels.first?.id ?? "" },
                    set: { newValue in
                        qrChannelID = newValue
                        startQRLogin()
                    }
                )) {
                    ForEach(qrChannels.indices, id: \.self) { index in
                        Text(verbatim: qrChannels[index].name).tag(qrChannels[index].id)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }

            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(.white)
                    .frame(width: 208, height: 208)
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4)

                if let qrImage {
                    Image(platformImage: qrImage)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 180, height: 180)
                        .blur(radius: overlayVisible ? 3 : 0)
                } else {
                    ProgressView()
                }

                if overlayVisible {
                    VStack(spacing: Theme.Spacing.lg) {
                        switch phase {
                        case .expired:
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.system(size: 34))
                                .foregroundStyle(Theme.accent)
                            Text("二维码已失效")
                                .font(AppFont.font(size: 12, weight: .medium))
                            Button("刷新") { startQRLogin() }
                                .buttonStyle(.borderedProminent)
                                .tint(Theme.accent)
                                .controlSize(.small)
                        case .scanned:
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 34))
                                .foregroundStyle(.green)
                            Text("已扫码")
                                .font(AppFont.font(size: 13, weight: .semibold))
                            Text("请在手机上确认")
                                .font(AppFont.font(size: 11))
                                .foregroundStyle(.secondary)
                        default:
                            EmptyView()
                        }
                    }
                    .padding(Theme.Spacing.xl)
                    .cyanStaticSurface(in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                }
            }

            Group {
                switch phase {
                case .loading:
                    Text("正在获取二维码…")
                case .waiting:
                    Text("打开\(platformName) App，扫一扫登录")
                case .scanned:
                    Text("等待手机确认…")
                case .expired:
                    Text("二维码已失效，请刷新")
                case .finishing:
                    Text("登录成功，正在同步账号…")
                case .failed(let message):
                    Text(message).foregroundStyle(Theme.accent)
                }
            }
            .font(AppFont.font(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Theme.Spacing.wide)

            if case .failed = phase {
                Button("重试") { startQRLogin() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .controlSize(.small)
            }

            #if os(iOS)
            Text(selectedChannel?.singleDeviceHint ?? "只有一台设备？截图二维码，到\(platformName) App 的扫一扫里选择相册识别，然后回到这里即可")
                .font(AppFont.font(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.wide)
            #endif
        }
    }

    private var overlayVisible: Bool {
        switch phase {
        case .expired, .scanned: return true
        default: return false
        }
    }

    private func startQRLogin(reusingKey: Bool = false) {
        guard let platform, !finished else { return }
        pollTask?.cancel()
        let existingKey = reusingKey ? qrKey : nil
        if existingKey == nil {
            phase = .loading
            qrImage = nil
            qrPrompt = nil
        } else {
            phase = .waiting
        }
        let channelID = selectedChannel?.id
        pollTask = Task {
            do {
                let key: String
                if let existingKey {
                    key = existingKey
                } else {
                    let qrCode = try await platform.createQRCode(channelID: channelID)
                    qrKey = qrCode.key
                    qrPrompt = qrCode.prompt
                    qrImage = Self.qrImage(from: qrCode)
                    phase = .waiting
                    key = qrCode.key
                }

                var consecutiveErrors = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1.5))
                    let state: PluginLoginState
                    do {
                        state = try await platform.checkLogin(key: key)
                        consecutiveErrors = 0
                    } catch {
                        // 切去平台 App 扫码时轮询会短暂失败，容忍
                        // 连续错误而非首错即放弃（同内置 LoginSheet）。
                        consecutiveErrors += 1
                        if consecutiveErrors >= 15 { throw error }
                        continue
                    }
                    switch state {
                    case .waiting:
                        if case .waiting = phase {} else { phase = .waiting }
                    case .scanned:
                        phase = .scanned
                    case .expired:
                        phase = .expired
                        qrKey = nil
                        return
                    case .error(let message):
                        phase = .failed(message)
                        return
                    case .confirmed(let result):
                        await completeSignIn(with: result)
                        return
                    }
                }
            } catch {
                if !Task.isCancelled {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - 短信

    private var smsSection: some View {
        VStack(spacing: Theme.Spacing.page) {
            if availableModes.contains(.qr) {
                HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                    Text("可能被\(platformName)风控拦截而不可用，推荐使用扫码登录")
                        .font(AppFont.font(size: 11.5))
                        .multilineTextAlignment(.leading)
                }
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, Theme.Spacing.xxl)
                .padding(.vertical, Theme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                .padding(.horizontal, Theme.Spacing.wide)
            }

            VStack(spacing: Theme.Spacing.xl) {
                HStack(spacing: Theme.Spacing.lg) {
                    Image(systemName: "iphone")
                        .font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 20)
                    Text("+86").font(AppFont.font(size: 15, weight: .medium))
                    Rectangle().fill(.quaternary).frame(width: 1, height: 20)
                    TextField("手机号", text: $phone)
                        .textFieldStyle(.plain).font(AppFont.font(size: 15))
                        #if os(iOS)
                        .keyboardType(.phonePad).textContentType(.telephoneNumber)
                        #endif
                }
                .fieldChrome()

                HStack(spacing: Theme.Spacing.lg) {
                    TextField("验证码", text: $code)
                        .textFieldStyle(.plain).font(AppFont.font(size: 15))
                        #if os(iOS)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                        #endif
                    Button { sendCode() } label: {
                        Group {
                            if smsSending {
                                ProgressView().controlSize(.small)
                            } else if smsCooldown > 0 {
                                Text("\(smsCooldown)s").monospacedDigit()
                            } else {
                                Text("获取验证码")
                            }
                        }
                        .font(AppFont.font(size: 13, weight: .medium))
                        .foregroundStyle(canSendCode ? Theme.accent : .secondary)
                    }
                    .buttonStyle(.plain).disabled(!canSendCode)
                }
                .fieldChrome()
            }
            .padding(.horizontal, Theme.Spacing.wide)

            if let smsMessage {
                Text(smsMessage)
                    .font(AppFont.font(size: 12)).foregroundStyle(Theme.accent)
                    .multilineTextAlignment(.center).padding(.horizontal, Theme.Spacing.wide)
            }

            if smsRiskBlocked {
                HStack(spacing: Theme.Spacing.lg) {
                    if availableModes.contains(.web) {
                        Button("改用网页登录") { mode = .web }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                            .controlSize(.small)
                    }
                    if availableModes.contains(.qr) {
                        Button("改用扫码登录") { mode = .qr }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }

            Button { loginWithCode() } label: {
                Group {
                    if smsLoggingIn {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Text("登录")
                    }
                }
                .font(AppFont.font(size: 15, weight: .semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity).padding(.vertical, Theme.Spacing.xxl)
                .background(
                    Capsule().fill(canLogin ? AnyShapeStyle(Theme.accentGradient)
                                            : AnyShapeStyle(Color.secondary.opacity(0.25)))
                )
            }
            .buttonStyle(.pressable).disabled(!canLogin)
            .padding(.horizontal, Theme.Spacing.wide).padding(.top, Theme.Spacing.micro)
        }
        .frame(minHeight: 300)
    }

    private var canSendCode: Bool { !smsSending && smsCooldown == 0 && phone.count >= 11 }
    private var canLogin: Bool { !smsLoggingIn && phone.count >= 11 && code.count >= 4 }

    private func sendCode() {
        guard let platform else { return }
        smsSending = true
        smsMessage = nil
        smsRiskBlocked = false
        Task {
            defer { smsSending = false }
            do {
                let resendSeconds = try await platform.sendSMSCode(phone: phone)
                smsMessage = String(localized: "验证码已发送")
                smsCooldown = max(resendSeconds, 0)
                cooldownTask?.cancel()
                cooldownTask = Task {
                    while smsCooldown > 0, !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        smsCooldown -= 1
                    }
                }
            } catch {
                applySMSError(error)
            }
        }
    }

    private func loginWithCode() {
        guard let platform else { return }
        smsLoggingIn = true
        smsMessage = nil
        smsRiskBlocked = false
        Task {
            defer { smsLoggingIn = false }
            do {
                let result = try await platform.smsLogin(phone: phone, code: code)
                await completeSignIn(with: result)
            } catch {
                applySMSError(error)
            }
        }
    }

    /// 短信被平台风控拦截时转成改走网页/扫码的提示（网易云
    /// -460/-462、QQ 20276 安全验证等以插件错误文案识别）。
    private func applySMSError(_ error: Error) {
        let message = error.localizedDescription
        let riskMarkers = ["风控", "-460", "-462", "20276", "安全验证", "验证页", "captcha", "risk"]
        if riskMarkers.contains(where: { message.contains($0) }) {
            smsRiskBlocked = true
            smsMessage = "短信登录被\(platformName)风控拦截，请改用扫码或网页登录"
        } else {
            smsMessage = message
        }
    }

    // MARK: - 网页

    private var webSection: some View {
        VStack(spacing: Theme.Spacing.section) {
            Image(systemName: "safari")
                .font(.system(size: 34))
                .foregroundStyle(Theme.accent)
            Text("在\(platformName)官方网页完成登录")
                .font(AppFont.font(.subheadline, weight: .semibold))
            Text("网页由插件打开并在本页内呈现，登录完成后自动同步账号。")
                .font(AppFont.font(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.wide)

            if case .failed(let message) = phase {
                Text(message)
                    .font(AppFont.font(size: 12))
                    .foregroundStyle(Theme.accent)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Spacing.wide)
            }

            Button { startWebLogin() } label: {
                Group {
                    if webLoggingIn {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("等待网页登录完成…")
                    } else {
                        Text("打开网页登录")
                    }
                }
                .font(AppFont.font(size: 15, weight: .semibold)).foregroundStyle(.white)
                .frame(maxWidth: .infinity).padding(.vertical, Theme.Spacing.xxl)
                .background(Capsule().fill(AnyShapeStyle(Theme.accentGradient)))
            }
            .buttonStyle(.pressable).disabled(webLoggingIn)
            .padding(.horizontal, Theme.Spacing.wide)

            if webLoggingIn {
                Button("取消网页登录") { cancelWebLogin() }
                    .buttonStyle(.plain)
                    .font(AppFont.font(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, Theme.Spacing.section)
    }

    private func startWebLogin() {
        guard let platform, !webLoggingIn, !finished else { return }
        webLoggingIn = true
        phase = .waiting
        webTask = Task {
            defer { webLoggingIn = false }
            do {
                let result = try await platform.webLogin()
                await completeSignIn(with: result)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func cancelWebLogin() {
        webTask?.cancel()
        webTask = nil
        if let platform {
            Task { await platform.cancelLogin() }
        }
    }

    // MARK: - 收尾

    private func prepare() {
        guard !prepared else { return }
        prepared = true
        guard let resolved = PluginManager.shared.platform(for: provider) else { return }
        platform = resolved
        signInToken = PluginInterface.shared.registerSignIn(pluginID: resolved.manifest.id)
        let methods = resolved.signInMethods
        var modes: [Mode] = []
        if methods.qr { modes.append(.qr) }
        if methods.sms { modes.append(.sms) }
        if methods.web { modes.append(.web) }
        availableModes = modes
        mode = modes.first ?? .qr
        qrChannelID = resolved.descriptor.qrChannels.first?.id
        if mode == .qr { startQRLogin() }
    }

    private func tearDown() {
        pollTask?.cancel()
        pollTask = nil
        cooldownTask?.cancel()
        cooldownTask = nil
        webTask?.cancel()
        webTask = nil
        guard let platform else {
            signInToken = nil
            return
        }
        if finished {
            // 登录已成功收尾：只释放 token，不再发取消，
            // 避免误伤刚建立的会话。
            signInToken = nil
            return
        }
        let key = qrKey
        Task { @MainActor in
            if let key { await platform.cancelQRCode(key: key) }
            await platform.cancelLogin()
            // 取消全部发出后再释放 token，网页会话在取消
            // 完成前仍按登录场景呈现。
            signInToken = nil
        }
    }

    /// 登录成功统一收尾：经 PluginAccountBridge 回写内置
    /// 存储并刷新账号门面（批次 A/D），随后关闭本页。
    private func completeSignIn(with result: PluginLoginResult) async {
        guard !finished else { return }
        finished = true
        phase = .finishing
        pollTask?.cancel()
        pollTask = nil
        do {
            let account = try await PluginAccountBridge.completeSignIn(provider: provider, result: result)
            FeedbackCenter.shared.show(String(localized: "欢迎回来，\(account.nickname)"), kind: .info)
            onSignedIn()
            dismiss()
        } catch {
            finished = false
            phase = .failed("登录成功但账号同步失败：\(error.localizedDescription)")
            FeedbackCenter.shared.show("账号同步失败，请重试登录", kind: .failure)
        }
    }

    // MARK: - 二维码图

    private static func qrImage(from qrCode: PluginQRCode) -> PlatformImage? {
        if let imageData = qrCode.imageData {
            #if os(macOS)
            if let image = NSImage(data: imageData) { return image }
            #else
            if let image = UIImage(data: imageData) { return image }
            #endif
        }
        guard let url = qrCode.url else { return nil }
        return generateQR(from: url)
    }

    private static func generateQR(from string: String) -> PlatformImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: 180, height: 180))
        #elseif os(iOS)
        return UIImage(cgImage: cgImage)
        #endif
    }
}

private extension View {
    func fieldChrome() -> some View {
        self
            .padding(.horizontal, Theme.Spacing.xxl).padding(.vertical, Theme.Spacing.xl)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous).strokeBorder(.primary.opacity(0.06), lineWidth: 1))
    }
}

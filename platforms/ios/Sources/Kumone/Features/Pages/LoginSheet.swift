import CoreImage.CIFilterBuiltins
import SwiftUI

struct LoginSheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case qr = "扫码登录"
        case sms = "手机验证码"

        var id: String { rawValue }
    }

    private enum Phase: Equatable {
        case loading
        case waiting          // 801
        case scanned(String)  // 802, nickname
        case expired          // 800
        case success
        case failed(String)
    }

    @State private var mode: Mode = .qr
    @State private var phase: Phase = .loading
    @State private var qrImage: PlatformImage?
    @State private var unikey: String?
    @State private var pollTask: Task<Void, Never>?

    // SMS login
    @State private var phone = ""
    @State private var code = ""
    @State private var smsCooldown = 0
    @State private var smsSending = false
    @State private var smsLoggingIn = false
    @State private var smsMessage: String?
    @State private var cooldownTask: Task<Void, Never>?

    @EnvironmentObject private var account: AccountStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: Theme.Spacing.section) {
            VStack(spacing: Theme.Spacing.sm) {
                Text("登录网易云音乐")
                    .font(AppFont.font(.title3, weight: .semibold))
                Picker("", selection: $mode) {
                    ForEach(Mode.allCases) { mode in
                        Text(LocalizedStringKey(mode.rawValue)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .padding(.top, Theme.Spacing.sm)
            }
            .padding(.top, Theme.Spacing.wide)

            switch mode {
            case .qr:
                qrSection
            case .sms:
                smsSection
            }

            Button("取消") {
                dismiss()
            }
            .buttonStyle(.plain)
            .font(AppFont.font(size: 12.5))
            .foregroundStyle(.secondary)
            .padding(.bottom, Theme.Spacing.section)
        }
        .frame(width: 320)
        .onAppear { startLogin() }
        .onDisappear {
            pollTask?.cancel()
            cooldownTask?.cancel()
        }
        // Coming back from the NetEase app (single-device flow): if polling
        // died while we were in the background, pick it up again.
        .onChange(of: scenePhase) { _ in
            guard scenePhase == .active, mode == .qr else { return }
            if case .failed = phase { startLogin(reusingKey: true) }
            else if pollTask == nil || pollTask?.isCancelled == true { startLogin(reusingKey: true) }
        }
        .onChange(of: mode) { _ in
            if mode == .qr, case .failed = phase { startLogin(reusingKey: true) }
        }
    }

    // MARK: - QR

    private var qrSection: some View {
        VStack(spacing: Theme.Spacing.section) {
            Text("使用网易云音乐 App 扫码登录")
                .font(AppFont.font(size: 12.5))
                .foregroundStyle(.secondary)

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
                            Button("刷新") {
                                startLogin()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                            .controlSize(.small)
                        case .scanned(let nickname):
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 34))
                                .foregroundStyle(.green)
                            Text("已扫码")
                                .font(AppFont.font(size: 13, weight: .semibold))
                            Text("\(nickname)，请在手机上确认")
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
                    Text("打开网易云音乐 App，扫一扫登录")
                case .scanned:
                    Text("等待手机确认…")
                case .expired:
                    Text("二维码已失效，请刷新")
                case .success:
                    Text("登录成功！")
                case .failed(let message):
                    Text(message).foregroundStyle(Theme.accent)
                }
            }
            .font(AppFont.font(size: 12))
            .foregroundStyle(.secondary)

            #if os(iOS)
            Text("只有一台设备？截图二维码，到网易云音乐 App 的扫一扫里选择相册识别，然后回到这里即可")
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

    /// Starts (or resumes) the QR login. Polling tolerates transient network
    /// errors (the app being backgrounded while the user scans) instead of
    /// giving up on the first failure.
    private func startLogin(reusingKey: Bool = false) {
        pollTask?.cancel()
        let existingKey = reusingKey ? unikey : nil
        if existingKey == nil {
            phase = .loading
            qrImage = nil
        } else {
            phase = .waiting
        }
        pollTask = Task {
            do {
                let key: String
                if let existingKey {
                    key = existingKey
                } else {
                    key = try await NeteaseAPI.qrKey()
                    unikey = key
                    qrImage = Self.generateQR(from: NeteaseAPI.qrLoginURL(unikey: key))
                    phase = .waiting
                }

                var consecutiveErrors = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1.2))
                    let check: NeteaseAPI.QRCheckResponse
                    do {
                        check = try await NeteaseAPI.qrCheck(unikey: key)
                        consecutiveErrors = 0
                    } catch {
                        consecutiveErrors += 1
                        if consecutiveErrors >= 15 { throw error }
                        continue
                    }
                    switch check.code {
                    case 800:
                        phase = .expired
                        unikey = nil
                        return
                    case 801:
                        if case .waiting = phase {} else { phase = .waiting }
                    case 802:
                        phase = .scanned(check.nickname ?? "")
                    case 803:
                        phase = .success
                        await account.bootstrap()
                        FeedbackCenter.shared.show(String(localized: "欢迎回来，\(account.profile?.nickname ?? "")"), kind: .info)
                        dismiss()
                        return
                    default:
                        break
                    }
                }
            } catch {
                if !Task.isCancelled {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - SMS

    private var smsSection: some View {
        VStack(spacing: Theme.Spacing.page) {
            HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                Text("可能被网易云风控拦截而不可用，推荐使用扫码登录")
                    .font(AppFont.font(size: 11.5))
                    .multilineTextAlignment(.leading)
            }
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, Theme.Spacing.xxl)
            .padding(.vertical, Theme.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
            .padding(.horizontal, Theme.Spacing.wide)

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
                    Button {
                        sendCode()
                    } label: {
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

            Button {
                loginWithCode()
            } label: {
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
        smsSending = true
        smsMessage = nil
        Task {
            defer { smsSending = false }
            do {
                try await NeteaseAPI.sendSMSCode(phone: phone)
                smsMessage = String(localized: "验证码已发送")
                smsCooldown = 60
                cooldownTask?.cancel()
                cooldownTask = Task {
                    while smsCooldown > 0, !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        smsCooldown -= 1
                    }
                }
            } catch {
                smsMessage = error.localizedDescription
            }
        }
    }

    private func loginWithCode() {
        smsLoggingIn = true
        smsMessage = nil
        Task {
            defer { smsLoggingIn = false }
            do {
                try await NeteaseAPI.loginCellphone(phone: phone, captcha: code)
                pollTask?.cancel()
                await account.bootstrap()
                FeedbackCenter.shared.show(String(localized: "欢迎回来，\(account.profile?.nickname ?? "")"), kind: .info)
                dismiss()
            } catch {
                smsMessage = error.localizedDescription
            }
        }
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

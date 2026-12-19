// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Ported from Coda 0.1.7 `PluginInterface.swift` (Wow-CaiCai/Coda,
// AGPL-3.0; see COPYING in the Coda repository), adapted to Cyanic.
//
// Adaptations (the plugin-facing behaviour is Coda's):
// - Toasts go through Cyanic's `FeedbackCenter` instead of Coda's
//   `ToastCenter`; the header uses Cyanic's `Theme` spacing tokens
//   and `AppFont` instead of Coda's `Theme.Typography`.
// - Sign-in registration is a retained token (`registerSignIn`)
//   instead of Coda's `ScriptQRLogin` table: Cyanic has no
//   `PlatformQRLogin` hierarchy, so the plugin sign-in sheet (wired
//   up by the integration task) retains the token while it is open
//   and reads `webSession` / `page` from this object, exactly as
//   Coda's `ScriptQRLogin.verification` did.
// - The file picker is a small local one following
//   `CodaChainFilePicker`'s pattern (direct
//   `UIDocumentPickerViewController` presentation, `asCopy`), but
//   it resumes with nil on cancellation: `CodaChainFilePicker`
//   drops its completion when the user cancels, which would leave
//   a plugin's `files.pick` call hanging forever.
// - A web session reloads after a web-content process termination
//   and clears its loading state on navigation failure (Coda left
//   a dead page up); finish-URL matching only counts main-frame
//   navigations, and non-web schemes are refused instead of
//   replacing the sign-in page with a load error.

import SwiftUI
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What plugins may show: a web page for signing in, a file picker, a toast,
/// and an external link (`coda.ui`, `coda.files.pick`). Each is shown with the
/// plugin's name, so the user knows who asked.
@MainActor
final class PluginInterface: ObservableObject, PluginInterfaceServices {
    static let shared = PluginInterface()

    @Published var webSession: PluginWebSession?
    /// The plugin page shown over the sign-in page.
    @Published private(set) var page: PluginWebPage?
    /// Sign-ins in progress, the only places that show a plugin page.
    /// A sign-in is in progress while its token is retained.
    private let signInTokens = NSHashTable<PluginSignInToken>.weakObjects()
    #if os(iOS)
    private let picker = PluginFilePicker()
    #endif

    private init() {}

    func install() { PluginServices.interface = self }

    func openWebSession(_ request: PluginWebSessionRequest, plugin: PluginManifest) async throws -> PluginWebSessionResult {
        // One page at a time; a new request ends the previous one.
        webSession?.finish(.failure(CancellationError()))
        let session = PluginWebSession(request: request, plugin: plugin, isOverSignIn: isSigningIn(plugin))
        webSession = session
        defer { if webSession === session { webSession = nil } }
        return try await withTaskCancellationHandler { try await session.run() } onCancel: { Task { @MainActor in session.cancel() } }
    }

    func openPage(_ request: PluginPageRequest, plugin: PluginManifest) -> any PluginPage {
        PluginWebPage(request: request, plugin: plugin, interface: self)
    }

    /// Marks a plugin sign-in as in progress. The caller retains the
    /// returned token for as long as its sign-in page is open;
    /// releasing it ends the sign-in. While a token is alive, web
    /// sessions and pages for that plugin are shown over the
    /// sign-in page instead of on the main window.
    func registerSignIn(pluginID: String) -> PluginSignInToken {
        let token = PluginSignInToken(pluginID: pluginID)
        signInTokens.add(token)
        return token
    }

    func isSigningIn(pluginID: String) -> Bool {
        signInTokens.allObjects.contains { $0.pluginID == pluginID }
    }

    private func isSigningIn(_ plugin: PluginManifest) -> Bool { isSigningIn(pluginID: plugin.id) }

    func show(_ page: PluginWebPage) -> Bool {
        guard isSigningIn(page.plugin) else { return false }
        if self.page !== page { self.page?.dismiss() }
        self.page = page
        return true
    }

    func hide(_ page: PluginWebPage) { if self.page === page { self.page = nil } }

    func openExternal(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    func toast(_ text: String, plugin: PluginManifest) {
        FeedbackCenter.shared.show("\(plugin.name.localized)：\(text.prefix(200))", kind: .info)
    }

    func pickFile(types: [String], plugin: PluginManifest) async throws -> URL? {
        let allowed = Self.contentTypes(for: types)
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = allowed
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "「\(plugin.name.localized)」请求选择一个文件")
        return await withCheckedContinuation { continuation in
            panel.begin { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
        }
        #else
        return try await picker.pick(allowed)
        #endif
    }

    /// The `types` a plugin passes to `files.pick`: file extensions,
    /// UTIs, or the category words `audio` / `image` / `video` /
    /// `text` (the runtime's own default is `["audio"]`, which a
    /// plain UTI lookup would miss, silently allowing any file).
    private static func contentTypes(for types: [String]) -> [UTType] {
        let categories: [String: UTType] = [
            "audio": .audio, "image": .image, "video": .movie, "text": .text,
        ]
        let resolved = types.compactMap { type in
            categories[type.lowercased()] ?? UTType(filenameExtension: type) ?? UTType(type)
        }
        return resolved.isEmpty ? [UTType.item] : resolved
    }
}

/// One in-progress plugin sign-in; see `PluginInterface.registerSignIn`.
final class PluginSignInToken: NSObject {
    let pluginID: String

    fileprivate init(pluginID: String) { self.pluginID = pluginID }
}

#if os(iOS)
/// The plugin file picker: one pick at a time, presented directly
/// with `UIDocumentPickerViewController` (SwiftUI's `fileImporter`
/// on iOS 26+ can leave files unselectable, as in
/// `CodaChainFilePicker`). Cancelling resumes with nil, and a new
/// pick ends the previous one with `CancellationError`.
@MainActor
private final class PluginFilePicker {
    private var continuation: CheckedContinuation<URL?, Error>?
    /// The picker holds its delegate weakly.
    private var pickerDelegate: PickerDelegate?
    private weak var presentedPicker: UIDocumentPickerViewController?

    func pick(_ allowedContentTypes: [UTType]) async throws -> URL? {
        // A new pick replaces any picker still up: dismiss it and
        // end its call, so no orphaned picker outlives its call.
        presentedPicker?.dismiss(animated: false)
        presentedPicker = nil
        pickerDelegate = nil
        finish(.failure(CancellationError()))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL?, Error>) in
                guard let presenter = Self.topViewController() else {
                    continuation.resume(throwing: CocoaError(.fileReadUnknown))
                    return
                }
                self.continuation = continuation
                let picker = UIDocumentPickerViewController(forOpeningContentTypes: allowedContentTypes, asCopy: true)
                picker.allowsMultipleSelection = false
                let delegate = PickerDelegate { [weak self] urls in
                    // Only the current picker may finish the call;
                    // a replaced picker's late callback is dropped.
                    guard let self, self.presentedPicker === picker else { return }
                    self.pickerDelegate = nil
                    self.presentedPicker = nil
                    self.finish(.success(urls?.first))
                }
                pickerDelegate = delegate
                picker.delegate = delegate
                presentedPicker = picker
                presenter.present(picker, animated: true)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.presentedPicker?.dismiss(animated: true)
                self?.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<URL?, Error>) {
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
        /// The picked URLs, or nil when cancelled.
        let onFinish: @MainActor ([URL]?) -> Void
        init(onFinish: @escaping @MainActor ([URL]?) -> Void) { self.onFinish = onFinish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            MainActor.assumeIsolated { onFinish(urls) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            MainActor.assumeIsolated { onFinish(nil) }
        }
    }
}
#endif

/// One plugin sign-in page: an isolated web view whose cookies go back to the
/// plugin once the page reaches the address or sets the cookie it waits for.
@MainActor
final class PluginWebSession: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    let request: PluginWebSessionRequest
    let pluginID: String
    let pluginName: String
    /// Asked for during the plugin's sign-in: the sign-in page shows it, because
    /// the main window cannot present anything while that page is open.
    let isOverSignIn: Bool
    let webView: WKWebView
    @Published private(set) var address = ""
    @Published private(set) var isLoading = false
    private var continuation: CheckedContinuation<PluginWebSessionResult, Error>?
    private var finished = false
    private var cookieWatch: Task<Void, Never>?

    init(request: PluginWebSessionRequest, plugin: PluginManifest, isOverSignIn: Bool) {
        self.request = request
        pluginID = plugin.id
        pluginName = plugin.name.localized
        self.isOverSignIn = isOverSignIn
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.customUserAgent = request.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    var title: String { request.title ?? String(localized: "\(pluginName) 登录") }

    func run() async throws -> PluginWebSessionResult {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in request.cookies {
            guard let name = cookie["name"], let value = cookie["value"] else { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .path: cookie["path"] ?? "/"]
            properties[.domain] = cookie["domain"] ?? request.url.host ?? ""
            if let made = HTTPCookie(properties: properties) { await store.setCookie(made) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            guard !finished else { return continuation.resume(throwing: CancellationError()) }
            self.continuation = continuation
            webView.load(URLRequest(url: request.url))
            watchCookies()
        }
    }

    func cancel() { finish(.failure(CancellationError())) }

    func reload() {
        guard !finished else { return }
        webView.load(URLRequest(url: webView.url ?? request.url))
    }

    func finish(_ result: Result<PluginWebSessionResult, Error>) {
        guard !finished else { return }
        finished = true
        cookieWatch?.cancel()
        webView.stopLoading()
        continuation?.resume(with: result)
        continuation = nil
    }

    /// `address` is where the page was heading when it matched; that load never starts.
    func complete(at address: String? = nil) {
        guard !finished else { return }
        let url = address ?? webView.url?.absoluteString ?? request.url.absoluteString
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            let list = cookies.map { cookie in
                ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path]
            }
            Task { @MainActor in self?.finish(.success(PluginWebSessionResult(url: url, cookies: list))) }
        }
    }

    // MARK: WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let address = navigationAction.request.url?.absoluteString ?? ""
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        // Only web navigations: an app-scheme jump (QQ / WeChat
        // sign-in hand-offs) would replace the sign-in page with a
        // load error and lose the flow.
        guard ["http", "https", "about", "data", "blob"].contains(scheme) else { return .cancel }
        // Only the main frame can finish the sign-in; a subframe
        // reaching a matching address is not the page arriving.
        guard navigationAction.targetFrame?.isMainFrame != false else { return .allow }
        let reached = await MainActor.run { request.finishURLPrefixes.contains { !$0.isEmpty && address.hasPrefix($0) } }
        if reached {
            await MainActor.run { complete(at: address) }
            return .cancel
        }
        return .allow
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor in
            address = webView.url?.host ?? ""
            isLoading = true
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in isLoading = false }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in isLoading = false }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in isLoading = false }
    }

    /// The system ended the page's process (common while the app
    /// was backgrounded mid sign-in): reload where the user was
    /// instead of leaving a blank page.
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in reload() }
    }

    // MARK: WKUIDelegate

    /// Sign-in with another service opens a window; there is only this one.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, action.request.url?.scheme == "https" { webView.load(action.request) }
        return nil
    }

    // MARK: Cookies

    /// Looks for the cookie that ends the sign-in while the page is open. Not a
    /// `WKHTTPCookieStoreObserver`: on NetEase's sign-in page WebKit never
    /// called it although cookies were set, and the page stayed up after the
    /// user had signed in.
    private func watchCookies() {
        guard !request.finishCookies.isEmpty else { return }
        cookieWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let store = self?.webView.configuration.websiteDataStore.httpCookieStore else { return }
                let cookies = await store.allCookies()
                guard let self, !self.finished else { return }
                guard cookies.contains(where: { !$0.value.isEmpty && self.request.finishCookies.contains($0.name) }) else { continue }
                // The reply's other cookies arrive one by one.
                try? await Task.sleep(for: .milliseconds(400))
                return self.complete()
            }
        }
    }
}

struct PluginWebSessionView: View {
    @ObservedObject var session: PluginWebSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.page) {
                VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                    Text(session.title)
                        .font(AppFont.font(.title2, weight: .semibold))
                        .lineLimit(1)
                    Text(session.address.isEmpty ? String(localized: "由插件「\(session.pluginName)」打开") : session.address)
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if session.isLoading { ProgressView().controlSize(.small) }
                Button {
                    session.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .accessibilityLabel("重新加载")
                Button("取消") { session.cancel() }
                    .font(AppFont.font(.body))
                if let finish = session.request.finishButton {
                    Button(finish) { session.complete() }
                        .font(AppFont.font(.body, weight: .semibold))
                }
            }
            .padding(Theme.Spacing.page)
            Divider()
            PluginWebBrowser(webView: session.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 600)
        #endif
    }
}

#if os(macOS)
struct PluginWebBrowser: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
struct PluginWebBrowser: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif

/// Hosts plugin pages on the main window. Mount once at the root
/// view; the plugin sign-in sheet shows sessions and pages that
/// are over a sign-in (`isOverSignIn`) itself.
struct PluginInterfaceHost: ViewModifier {
    @ObservedObject private var interface = PluginInterface.shared

    func body(content: Content) -> some View {
        content
            .onAppear { interface.install() }
            .sheet(item: Binding(get: { interface.webSession.flatMap { $0.isOverSignIn ? nil : $0 } },
                                 set: { if $0 == nil, interface.webSession?.isOverSignIn == false { interface.webSession?.cancel() } })) { session in
                PluginWebSessionView(session: session)
                    .interactiveDismissDisabled()
            }
    }
}

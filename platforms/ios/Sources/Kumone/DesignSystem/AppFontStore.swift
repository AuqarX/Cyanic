#if os(iOS)
import CoreText
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 用户导入的第三方字体。导入后经 AppFont 统一解析
/// 覆盖全软件文字（build126 真全局）；系统菜单、分享
/// 面板、键盘与锁屏 Live Activity 属系统渲染，不在
/// 覆盖面内。单曲行序号数字固定 OPPO Sans，不随导入
/// 字体变化。
@MainActor
final class AppFontStore {
    static let shared = AppFontStore()

    private let fileName = "custom-font.dat"

    private init() {
        RankNumeralFont.registerIfNeeded()
        registerSavedFont()
    }

    func install(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let provider = CGDataProvider(data: data as CFData),
              let cgFont = CGFont(provider),
              let name = cgFont.postScriptName as String?,
              !name.isEmpty else { return nil }
        // Validate before persisting: registration must
        // succeed and the face must resolve, otherwise the
        // file is rejected and the current font stays.
        var registerError: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterGraphicsFont(
            cgFont, &registerError
        )
        registerError?.release()
        // Re-registering an already-registered face
        // returns false; if the name resolves, the font
        // is usable and the import counts as success.
        _ = registered
        guard UIFont(name: name, size: 12) != nil else {
            return nil
        }
        do {
            try data.write(to: fontURL, options: .atomic)
        } catch {
            return nil
        }
        UserDefaults.standard.set(name, forKey: AppAppearanceKeys.customFont)
        apply(name)
        AppFont.invalidate()
        return name
    }

    func clear() {
        UserDefaults.standard.removeObject(forKey: AppAppearanceKeys.customFont)
        try? FileManager.default.removeItem(at: fontURL)
        apply(nil)
    }

    private func registerSavedFont() {
        guard let data = try? Data(contentsOf: fontURL),
              let provider = CGDataProvider(data: data as CFData),
              let cgFont = CGFont(provider),
              let savedName = cgFont.postScriptName as String? else {
            // Unreadable saved font: clear the stale name
            // too, or Settings would show a phantom font
            // while the UI renders the system font.
            if UserDefaults.standard.string(
                forKey: AppAppearanceKeys.customFont
            ) != nil {
                UserDefaults.standard.removeObject(
                    forKey: AppAppearanceKeys.customFont
                )
                try? FileManager.default.removeItem(at: fontURL)
                apply(nil)
            }
            return
        }
        var registerError: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterGraphicsFont(
            cgFont, &registerError
        )
        registerError?.release()
        _ = registered
        guard UIFont(name: savedName, size: 12) != nil else {
            // Saved font no longer resolves: drop it so the
            // app falls back to the system font cleanly.
            UserDefaults.standard.removeObject(
                forKey: AppAppearanceKeys.customFont
            )
            try? FileManager.default.removeItem(at: fontURL)
            apply(nil)
            return
        }
        apply(savedName)
    }

    private func apply(_ name: String?) {
        AppFont.setImported(name: name)
        NotificationCenter.default.post(name: .echoCustomFontDidChange, object: name)
    }

    private var fontURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(fileName)
    }
}

extension Notification.Name {
    static let echoCustomFontDidChange = Notification.Name("echoCustomFontDidChange")
}

struct EchoCustomFontModifier: ViewModifier {
    @AppStorage(AppAppearanceKeys.customFont) private var fontName = ""

    func body(content: Content) -> some View {
        // Register the saved font synchronously on first
        // render: AppFontStore init does the registration,
        // and touching shared here guarantees it happens
        // before any child resolves a font (the .task in
        // IOSMainWindow runs after the first frame).
        _ = AppFontStore.shared
        // Keep the resolver in sync before children render;
        // the @AppStorage change re-renders the tree and
        // AppFont.version invalidates Equatable rows.
        AppFont.setImported(name: fontName.isEmpty ? nil : fontName)
        return content.font(
            fontName.isEmpty ? nil : AppFont.font(.body)
        )
    }
}

/// 字体文件选择器。用 sheet 打开系统文件选择器，避免和其他 fileImporter 叠加后无法弹出。
struct FontDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.font]
        if let ttf = UTType(filenameExtension: "ttf") { types.append(ttf) }
        if let otf = UTType(filenameExtension: "otf") { types.append(otf) }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
#endif

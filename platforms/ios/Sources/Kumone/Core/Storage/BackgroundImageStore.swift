#if os(iOS)
import PhotosUI
import Observation
import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Owns the user-selected wallpaper used by the iOS shell and now-playing
/// page. The image is normalized before it is stored so a camera original
/// cannot become a multi-hundred-megabyte UserDefaults value.
@MainActor
@Observable
final class BackgroundImageStore {
    static let shared = BackgroundImageStore()

    var photoSelection: PhotosPickerItem?
    var darkPhotoSelection: PhotosPickerItem?
    private(set) var image: UIImage?
    private(set) var darkImage: UIImage?
    private(set) var isImporting = false
    var blurRadius: Double {
        didSet { UserDefaults.standard.set(blurRadius, forKey: Keys.blurRadius) }
    }
    var syncToPlayer: Bool {
        didSet { UserDefaults.standard.set(syncToPlayer, forKey: Keys.syncToPlayer) }
    }
    var syncToApp: Bool {
        didSet { UserDefaults.standard.set(syncToApp, forKey: Keys.syncToApp) }
    }

    private enum Keys {
        static let path = "moumusic.background.path.v1"
        static let fallbackData = "moumusic.background.data.v1"
        static let darkPath = "moumusic.background.dark.path.v1"
        static let darkFallbackData = "moumusic.background.dark.data.v1"
        static let blurRadius = "moumusic.background.blur.v1"
        static let syncToPlayer = "moumusic.background.syncPlayer.v1"
        static let syncToApp = "moumusic.background.syncApp.v1"
    }

    @ObservationIgnored private let fileName = "wallpaper.jpg"
    @ObservationIgnored private let darkFileName = "wallpaper-dark.jpg"

    /// True while a wallpaper is shown behind the app: cards then use flat tints instead of
    /// blur / glass so the picture stays sharp (the 背景模糊 slider only blurs the picture itself).
    var appWallpaperActive: Bool { (image != nil || darkImage != nil) && syncToApp }

    /// Light and dark each keep their own picture. A scheme without its own
    /// picture falls back to the other one, then to the legacy single image.
    func image(for scheme: ColorScheme) -> UIImage? {
        if scheme == .dark { return darkImage ?? image }
        return image ?? darkImage
    }

    /// Bumped per slot by `save`/`clear` so a slow background
    /// restore can never overwrite a wallpaper the user changed
    /// meanwhile (changing the light one must not drop the dark
    /// restore, and vice versa).
    @ObservationIgnored private var lightRestoreGeneration = 0
    @ObservationIgnored private var darkRestoreGeneration = 0

    private init() {
        photoSelection = nil
        darkPhotoSelection = nil
        blurRadius = UserDefaults.standard.object(forKey: Keys.blurRadius) as? Double ?? 8
        syncToPlayer = UserDefaults.standard.object(forKey: Keys.syncToPlayer) as? Bool ?? true
        syncToApp = UserDefaults.standard.object(forKey: Keys.syncToApp) as? Bool ?? true
        Self.migrateLegacyDynamicWallpaper(into: self)
        // The wallpapers themselves (file read, possible base64
        // fallback decode + rewrite) load off the main actor:
        // this store is touched while the root view is built, and
        // the shell simply paints without a wallpaper until the
        // images land a moment later.
        Task { [weak self] in
            let restored = await Task.detached(priority: .userInitiated) {
                (light: Self.loadStoredImageData(pathKey: Keys.path,
                                                 fallbackKey: Keys.fallbackData,
                                                 fileName: "wallpaper.jpg"),
                 dark: Self.loadStoredImageData(pathKey: Keys.darkPath,
                                                fallbackKey: Keys.darkFallbackData,
                                                fileName: "wallpaper-dark.jpg"))
            }.value
            guard let self else { return }
            if self.lightRestoreGeneration == 0, let light = restored.light {
                self.image = UIImage(data: light)
            }
            if self.darkRestoreGeneration == 0, let dark = restored.dark {
                self.darkImage = UIImage(data: dark)
            }
        }
    }

    /// 动态壁纸功能已删除（#145）：存量用户若此前启用
    /// 动态壁纸，壁纸同步的有效值以动态壁纸的开关为
    /// 准；迁移时把该有效值落到静态壁纸开关，避免删
    /// 除后静态壁纸的同步状态跳变。随后清掉动态壁纸
    /// 的全部设置键与其图片目录（功能已不存在，留着
    /// 只会变成无法管理的占用）。只在静态壁纸 store
    /// 首次初始化时跑一次，键清掉后自然不再重复。
    private static func migrateLegacyDynamicWallpaper(into store: BackgroundImageStore) {
        let defaults = UserDefaults.standard
        let legacyKeys = [
            "moumusic.dynamicWallpaper.enabled",
            "moumusic.dynamicWallpaper.kind",
            "moumusic.dynamicWallpaper.speed",
            "moumusic.dynamicWallpaper.intensity",
            "moumusic.dynamicWallpaper.syncToApp",
            "moumusic.dynamicWallpaper.syncToPlayer",
            "moumusic.dynamicWallpaper.dotsStyle",
        ]
        guard legacyKeys.contains(where: { defaults.object(forKey: $0) != nil }) else { return }
        if defaults.object(forKey: "moumusic.dynamicWallpaper.enabled") as? Bool == true {
            let app = defaults.object(forKey: "moumusic.dynamicWallpaper.syncToApp") as? Bool ?? true
            let player = defaults.object(forKey: "moumusic.dynamicWallpaper.syncToPlayer") as? Bool ?? true
            store.syncToApp = app
            store.syncToPlayer = player
            defaults.set(app, forKey: Keys.syncToApp)
            defaults.set(player, forKey: Keys.syncToPlayer)
        }
        for key in legacyKeys { defaults.removeObject(forKey: key) }
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(
                at: support.appendingPathComponent("DynamicWallpaper", isDirectory: true))
        }
    }

    func importSelection() async {
        await importWallpaper(selection: photoSelection, dark: false) { photoSelection = nil }
    }

    func importDarkSelection() async {
        await importWallpaper(selection: darkPhotoSelection, dark: true) { darkPhotoSelection = nil }
    }

    private func importWallpaper(selection: PhotosPickerItem?, dark: Bool, clearSelection: () -> Void) async {
        guard let selection else { return }
        guard !isImporting else { return }
        isImporting = true
        defer { clearSelection() }
        defer { isImporting = false }

        do {
            guard let data = try await loadImageData(from: selection),
                  save(data: data, dark: dark) else {
                FeedbackCenter.shared.show("无法读取图片，请重新选择", kind: .failure)
                return
            }

            // A selected wallpaper should be visible immediately. The user
            // can still turn either destination off from Settings afterwards.
            // 顺带开启的两个同步开关不逐项弹反馈，避免覆盖
            // 本条导入结果文案。
            FeedbackCenter.shared.settingFeedbackSuppressed = true
            syncToApp = true
            syncToPlayer = true
            FeedbackCenter.shared.settingFeedbackSuppressed = false
            FeedbackCenter.shared.show("背景图片已更新", kind: .success)
        } catch {
            FeedbackCenter.shared.show("背景图片读取失败，请检查照片权限", kind: .failure)
        }
    }

    private func loadImageData(from selection: PhotosPickerItem) async throws -> Data? {
        // Some PhotosPicker providers expose a transferable image while
        // others expose only public.data. Try both representations; this
        // covers iCloud, HEIC, Files and third-party photo providers.
        do {
            if let data = try await selection.loadTransferable(type: Data.self),
               UIImage(data: data) != nil {
                return data
            }
        } catch {
            // Fall through to the image representation below.
        }
        // The explicit image Transferable keeps this compatible with the
        // iOS 16 PhotosPicker API, which has no loadDataRepresentation API.
        return try await selection.loadTransferable(type: ImageTransfer.self)?.data
    }

    @discardableResult
    func save(data: Data, dark: Bool = false) -> Bool {
        if dark { darkRestoreGeneration &+= 1 } else { lightRestoreGeneration &+= 1 }
        guard let normalized = normalizedJPEG(from: data) else { return false }
        let name = dark ? darkFileName : fileName
        let pathKey = dark ? Keys.darkPath : Keys.path
        let fallbackKey = dark ? Keys.darkFallbackData : Keys.fallbackData
        do {
            let url = try storageURL(fileName: name)
            try normalized.write(to: url, options: .atomic)
            UserDefaults.standard.set(url.path, forKey: pathKey)
            // The small fallback makes app backup/restore and an upgraded
            // sandbox resilient without putting the full source image in the
            // normal settings payload.
            UserDefaults.standard.set(normalized.base64EncodedString(), forKey: fallbackKey)
            let loaded = UIImage(data: normalized)
            if dark { darkImage = loaded } else { image = loaded }
            return loaded != nil
        } catch {
            return false
        }
    }

    func clear(dark: Bool = false) {
        if dark { darkRestoreGeneration &+= 1 } else { lightRestoreGeneration &+= 1 }
        let pathKey = dark ? Keys.darkPath : Keys.path
        let fallbackKey = dark ? Keys.darkFallbackData : Keys.fallbackData
        if let path = UserDefaults.standard.string(forKey: pathKey) {
            try? FileManager.default.removeItem(atPath: path)
        }
        UserDefaults.standard.removeObject(forKey: pathKey)
        UserDefaults.standard.removeObject(forKey: fallbackKey)
        if dark {
            darkPhotoSelection = nil
            darkImage = nil
        } else {
            photoSelection = nil
            image = nil
        }
    }

    private func storageURL(fileName: String? = nil) throws -> URL {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("EchoMusicBackground", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        return directory.appendingPathComponent(fileName ?? self.fileName)
    }

    /// Background-safe twin of the old synchronous loader: file
    /// read and the base64 fallback decode happen off the main
    /// actor; only the `UIImage` creation and publication stay on
    /// it. A file that exists but does not decode as an image
    /// falls through to the base64 fallback exactly as before.
    private nonisolated static func loadStoredImageData(pathKey: String,
                                                        fallbackKey: String,
                                                        fileName: String) -> Data? {
        if let path = UserDefaults.standard.string(forKey: pathKey),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           UIImage(data: data) != nil {
            return data
        }
        guard let encoded = UserDefaults.standard.string(forKey: fallbackKey),
              let data = Data(base64Encoded: encoded),
              UIImage(data: data) != nil else { return nil }
        if let url = try? backgroundStorageURL(fileName: fileName) {
            try? data.write(to: url, options: .atomic)
            UserDefaults.standard.set(url.path, forKey: pathKey)
        }
        return data
    }

    private nonisolated static func backgroundStorageURL(fileName: String) throws -> URL {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("EchoMusicBackground", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        return directory.appendingPathComponent(fileName)
    }

    private func normalizedJPEG(from data: Data) -> Data? {
        guard let source = UIImage(data: data), source.size.width > 0, source.size.height > 0 else {
            return nil
        }
        let longestSide = max(source.size.width, source.size.height)
        let scale = min(1, 1600 / longestSide)
        let targetSize = CGSize(width: max(1, source.size.width * scale),
                                height: max(1, source.size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let rendered = renderer.image { _ in
            source.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.jpegData(compressionQuality: 0.86)
    }
}

private struct ImageTransfer: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in
            ImageTransfer(data: data)
        }
    }
}

/// Shared wallpaper renderer. It deliberately keeps the artwork dimmed so
/// text, lyrics and the native iOS glass controls remain readable.
struct MoumusicWallpaperView: View {
    let image: UIImage
    var blurRadius: CGFloat = 0
    var dimAmount: CGFloat = 0.24

    var body: some View {
        GeometryReader { proxy in
            // 降采样后模糊（Coda 借鉴 #4）：半径 >2 时
            // 1/4 分辨率渲染 + 半径/4 模糊栅格化再
            // 放大，全屏壁纸不再逐帧全屏滤波。
            let downscale: CGFloat = blurRadius > 2 ? 4 : 1
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width / downscale,
                       height: proxy.size.height / downscale)
                .clipped()
                .blur(radius: blurRadius / downscale)
                .drawingGroup()
                .scaleEffect(downscale * 1.05)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .overlay(Color.black.opacity(dimAmount))
                .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 全 App 统一的页面背板（fix180）：四 tab 的导航容器
/// 背景、tab 过渡打底与「我的」页壁纸对齐背景共用同一
/// 呈现——壁纸同步时取当前方案壁纸（同图、同模糊、
/// 同 0.16 压暗），深色模式再叠一层深色渐变压罩把
/// 亮壁纸压入深色明暗族；无壁纸时回系统底色。过渡
/// 缩放露边与页面透明区只露这层同源背板，不露窗体
/// 底色，四 tab 明暗同口径、互切不闪跳。
struct AppWallpaperBackdropView: View {
    let resolvedColorScheme: ColorScheme

    private var backgroundStore = BackgroundImageStore.shared

    /// 壁纸同步到应用页面的有效值，与设置页开关同
    /// 口径：只看静态壁纸的同步开关。
    private var effectiveWallpaperSyncToApp: Bool {
        backgroundStore.syncToApp
    }

    init(resolvedColorScheme: ColorScheme) {
        self.resolvedColorScheme = resolvedColorScheme
    }

    var body: some View {
        Group {
            if effectiveWallpaperSyncToApp,
               let image = backgroundStore.image(for: resolvedColorScheme) {
                ZStack {
                    MoumusicWallpaperView(
                        image: image,
                        blurRadius: backgroundStore.blurRadius,
                        dimAmount: 0.16
                    )
                    if resolvedColorScheme == .dark {
                        // 深色压罩：亮壁纸（或深色方案回退
                        // 到浅色图时）压入深色明暗族，与
                        // 「我的」页压暗封面同量级，白字
                        // 与玻璃面在四 tab 都够对比。
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.40), location: 0),
                                .init(color: .black.opacity(0.54), location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom)
                    }
                }
            } else {
                Color(uiColor: .systemBackground)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(AppAnimation.smooth, value: backgroundStore.image != nil)
        .animation(AppAnimation.smooth, value: resolvedColorScheme)
    }
}

/// A low-frequency artwork glow migrated from Beans' AmbientGlowView.
/// The glow is artwork-driven rather than a second global wallpaper layer,
/// and is drawn as a static frame (the former ambience settings were
/// removed; this keeps the previous default look).
struct MoumusicAmbientGlow: View {
    let colors: ArtworkColors
    let isPlaying: Bool

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let time = 1.7
            let primaryCenter = CGPoint(
                x: size.width * (0.5 + 0.18 * sin(time * 0.25)),
                y: size.height * (0.30 + 0.12 * cos(time * 0.20))
            )
            let secondaryXOffset = 0.20 * cos(time * 0.22 + 1.7)
            let secondaryYOffset = 0.12 * sin(time * 0.18 + 2.3)
            let secondaryCenter = CGPoint(
                x: size.width * (0.5 + secondaryXOffset),
                y: size.height * (0.72 + secondaryYOffset)
            )
            let primaryRadius = min(size.width, size.height) * 0.55
            let secondaryRadius = min(size.width, size.height) * 0.42
            let safeBreath = 0.6
            let breathing = 0.85 + 0.15 * sin(time * 1.1)

            context.fill(
                Path(ellipseIn: CGRect(
                    x: primaryCenter.x - primaryRadius,
                    y: primaryCenter.y - primaryRadius,
                    width: primaryRadius * 2,
                    height: primaryRadius * 2
                )),
                with: .radialGradient(
                    Gradient(colors: [
                        colors.primary.opacity(0.20 * breathing * safeBreath),
                        colors.primary.opacity(0)
                    ]),
                    center: primaryCenter,
                    startRadius: 0,
                    endRadius: primaryRadius
                )
            )
            context.fill(
                Path(ellipseIn: CGRect(
                    x: secondaryCenter.x - secondaryRadius,
                    y: secondaryCenter.y - secondaryRadius,
                    width: secondaryRadius * 2,
                    height: secondaryRadius * 2
                )),
                with: .radialGradient(
                    Gradient(colors: [
                        colors.secondary.opacity(0.16 * safeBreath),
                        colors.secondary.opacity(0)
                    ]),
                    center: secondaryCenter,
                    startRadius: 0,
                    endRadius: secondaryRadius
                )
            )
        }
        .drawingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif

#if os(iOS)
import PhotosUI
import SwiftUI
import UIKit

/// Custom avatar and card background for the profile card on the 我的 page.
@MainActor
final class ProfileAppearanceStore: ObservableObject {
    static let shared = ProfileAppearanceStore()

    @Published private(set) var avatar: UIImage?
    @Published private(set) var background: UIImage?
    /// Album picture for the Moumusic ID card, with the framing the user chose.
    @Published private(set) var cardBackground: UIImage?
    @Published var cardZoom: Double = 1 {
        didSet { UserDefaults.standard.set(cardZoom, forKey: "\(scope).profile.card.zoom") }
    }
    @Published var cardOffsetX: Double = 0 {
        didSet { UserDefaults.standard.set(cardOffsetX, forKey: "\(scope).profile.card.x") }
    }
    @Published var cardOffsetY: Double = 0 {
        didSet { UserDefaults.standard.set(cardOffsetY, forKey: "\(scope).profile.card.y") }
    }
    @Published var nickname: String = UserDefaults.standard.string(forKey: "moumusic.profile.nickname") ?? "" {
        didSet { UserDefaults.standard.set(nickname.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "moumusic.profile.nickname") }
    }

    private let scope: String
    var scopeName: String { scope }
    private static var platformStores: [String: ProfileAppearanceStore] = [:]

    static func cardStore(for platform: String) -> ProfileAppearanceStore {
        if platform == "moumusic" { return shared }
        if let store = platformStores[platform] { return store }
        let store = ProfileAppearanceStore(scope: platform)
        platformStores[platform] = store
        return store
    }

    @Published var cardBlur: Double = 0 {
        didSet { UserDefaults.standard.set(cardBlur, forKey: "\(scope).profile.card.blur") }
    }
    @Published var cardBackgroundHidden = false {
        didSet { UserDefaults.standard.set(cardBackgroundHidden, forKey: "\(scope).profile.card.hidden") }
    }

    private var cardURL: URL { Self.url(scope == "moumusic" ? "card" : "card-\(scope)") }

    private init(scope: String = "moumusic") {
        self.scope = scope
        avatar = UIImage(contentsOfFile: Self.url("avatar").path)
        background = UIImage(contentsOfFile: Self.url("background").path)
        cardBackground = UIImage(contentsOfFile: cardURL.path)
        cardZoom = Self.bounded(UserDefaults.standard.object(forKey: "\(scope).profile.card.zoom") as? Double ?? 1, in: 1...3, fallback: 1)
        cardOffsetX = Self.bounded(UserDefaults.standard.double(forKey: "\(scope).profile.card.x"), in: -1...1)
        cardOffsetY = Self.bounded(UserDefaults.standard.double(forKey: "\(scope).profile.card.y"), in: -1...1)
        cardBlur = Self.bounded(UserDefaults.standard.double(forKey: "\(scope).profile.card.blur"), in: 0...30)
        cardBackgroundHidden = UserDefaults.standard.bool(forKey: "\(scope).profile.card.hidden")
    }

    nonisolated static func bounded(_ value: Double, in range: ClosedRange<Double>, fallback: Double = 0) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }

    func setCardBackground(_ data: Data) {
        guard let image = UIImage(data: data) else { return }
        let scale = min(1, 1600 / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let rendered = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        try? rendered.jpegData(compressionQuality: 0.88)?.write(to: cardURL, options: .atomic)
        cardBackground = rendered
        cardBackgroundHidden = false
        cardZoom = 1
        cardOffsetX = 0
        cardOffsetY = 0
    }

    func resetCardBackground() {
        try? FileManager.default.removeItem(at: cardURL)
        cardBackground = nil
        cardBackgroundHidden = true
        cardZoom = 1
        cardOffsetX = 0
        cardOffsetY = 0
        cardBlur = 0
    }

    private static func url(_ name: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("profile-\(name).jpg")
    }

    func setAvatar(_ data: Data) {
        guard let image = UIImage(data: data) else { return }
        let side = min(image.size.width, image.size.height)
        let crop = CGRect(x: (image.size.width - side) / 2, y: (image.size.height - side) / 2, width: side, height: side)
        let target = CGSize(width: 512, height: 512)
        let rendered = UIGraphicsImageRenderer(size: target).image { _ in
            let scale = target.width / side
            image.draw(in: CGRect(x: -crop.origin.x * scale, y: -crop.origin.y * scale,
                                  width: image.size.width * scale, height: image.size.height * scale))
        }
        try? rendered.jpegData(compressionQuality: 0.9)?.write(to: Self.url("avatar"), options: .atomic)
        avatar = rendered
    }

    func setBackground(_ data: Data) {
        guard let image = UIImage(data: data) else { return }
        let maxSide: CGFloat = 1400
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let rendered = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        try? rendered.jpegData(compressionQuality: 0.85)?.write(to: Self.url("background"), options: .atomic)
        background = rendered
    }

    func resetAvatar() {
        try? FileManager.default.removeItem(at: Self.url("avatar"))
        avatar = nil
    }

    func resetBackground() {
        try? FileManager.default.removeItem(at: Self.url("background"))
        background = nil
    }
}

/// The picture of the Moumusic ID card, zoomed and shifted by the user's framing.
struct ProfileCardBackgroundView: View {
    let image: UIImage
    let zoom: Double
    let x: Double
    let y: Double
    var blur: Double = 0

    var body: some View {
        GeometryReader { proxy in
            let zoom = ProfileAppearanceStore.bounded(zoom, in: 1...3, fallback: 1)
            let scale = max(proxy.size.width / max(1, image.size.width),
                            proxy.size.height / max(1, image.size.height)) * zoom
            let width = image.size.width * scale
            let height = image.size.height * scale
            let horizontal = ProfileAppearanceStore.bounded(x, in: -1...1)
            let vertical = ProfileAppearanceStore.bounded(y, in: -1...1)
            Image(uiImage: image)
                .resizable()
                .frame(width: width, height: height)
                .blur(radius: ProfileAppearanceStore.bounded(blur, in: 0...30), opaque: true)
                .position(x: proxy.size.width / 2 + horizontal * max(0, width - proxy.size.width) / 2,
                          y: proxy.size.height / 2 + vertical * max(0, height - proxy.size.height) / 2)
        }
        .clipped()
    }
}

struct ProfileCardBackgroundEditor: View {
    @ObservedObject var store: ProfileAppearanceStore
    @Environment(\.dismiss) private var dismiss
    @State private var item: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            Form {
                Section("背景图片") {
                    PhotosPicker(selection: $item, matching: .images) {
                        Label("从相册选择图片", systemImage: "photo.on.rectangle")
                    }
                    if store.cardBackground != nil {
                        VStack(spacing: 10) {
                            Image(systemName: "person.crop.circle.fill").font(.largeTitle)
                            Text("个人卡片预览").font(.headline)
                            Text("昵称 · 关注 · 粉丝").font(.caption).profileCardForeground(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 180)
                        .editableProfileCardBackground(store.scopeName, cornerRadius: 18, showsEditor: false)
                        control("模糊", value: $store.cardBlur, range: 0...30)
                        control("缩放", value: $store.cardZoom, range: 1...3)
                        control("水平位置", value: $store.cardOffsetX, range: -1...1)
                        control("垂直位置", value: $store.cardOffsetY, range: -1...1)
                        Button("还原取景") {
                            store.cardZoom = 1
                            store.cardOffsetX = 0
                            store.cardOffsetY = 0
                            store.cardBlur = 0
                        }
                    }
                    Button("重置为无背景", role: .destructive) { store.resetCardBackground() }
                }
                Section {
                    Text("图片和取景设置仅保存在本机，调整后自动保存。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("编辑卡片背景")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .onChange(of: item) { selected in
                guard let selected else { return }
                Task {
                    if let data = try? await selected.loadTransferable(type: Data.self) { store.setCardBackground(data) }
                    item = nil
                }
            }
        }
    }

    private func control(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range)
        }
    }
}

private struct ProfileCardInkKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    var profileCardInk: Color? {
        get { self[ProfileCardInkKey.self] }
        set { self[ProfileCardInkKey.self] = newValue }
    }
}

private struct ProfileCardForeground<Style: ShapeStyle>: ViewModifier {
    @Environment(\.profileCardInk) private var ink
    let fallback: Style

    @ViewBuilder func body(content: Content) -> some View {
        if let ink { content.foregroundStyle(ink) }
        else { content.foregroundStyle(fallback) }
    }
}

struct ProfileCardMembershipBadge: View {
    let title: String
    @Environment(\.profileCardInk) private var ink

    var body: some View {
        if let ink {
            Label(title, systemImage: "crown.fill")
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(ink)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(ink.opacity(0.12), in: Capsule())
        } else {
            PlatformMembershipBadge(title: title)
        }
    }
}

private struct ProfileCardColorScheme: ViewModifier {
    let ink: Color?

    @ViewBuilder func body(content: Content) -> some View {
        if let ink { content.environment(\.colorScheme, ink == .white ? .dark : .light) }
        else { content }
    }
}

private struct ProfileCardSample: Equatable {
    let imageID: ObjectIdentifier?
    let size: CGSize
    let zoom: Double
    let x: Double
    let y: Double
    let blur: Double
    let hidden: Bool

    func usesWhiteInk(image: UIImage?) -> Bool {
        guard let image, size.width > 0, size.height > 0 else { return false }
        let scale = max(size.width / max(1, image.size.width), size.height / max(1, image.size.height))
            * ProfileAppearanceStore.bounded(zoom, in: 1...3, fallback: 1)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let originX = (size.width - width) / 2 + ProfileAppearanceStore.bounded(x, in: -1...1) * max(0, width - size.width) / 2
        let originY = (size.height - height) / 2 + ProfileAppearanceStore.bounded(y, in: -1...1) * max(0, height - size.height) / 2
        var pixels = [UInt8](repeating: 0, count: 32 * 32 * 4)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let sampled = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).image { _ in
            image.draw(in: CGRect(x: originX * 32 / size.width, y: originY * 32 / size.height,
                                  width: width * 32 / size.width, height: height * 32 / size.height))
        }
        guard let cgImage = sampled.cgImage else { return false }
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 32, height: 32, bitsPerComponent: 8,
                                          bytesPerRow: 32 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 32, height: 32))
            return true
        }
        guard rendered else { return false }
        func linear(_ value: UInt8) -> Double {
            let value = Double(value) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        var luminance = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            luminance += 0.2126 * linear(pixels[index]) + 0.7152 * linear(pixels[index + 1]) + 0.0722 * linear(pixels[index + 2])
        }
        return luminance / 1024 < 0.179
    }
}

private struct EditableProfileCardBackground: ViewModifier {
    @ObservedObject var store: ProfileAppearanceStore
    var rendersBackground: Bool
    var cornerRadius: CGFloat
    var showsEditor: Bool
    @State private var editing = false
    @State private var whiteInk = false

    private var ink: Color? {
        store.cardBackground != nil && !store.cardBackgroundHidden ? (whiteInk ? .white : .black) : nil
    }

    func body(content: Content) -> some View {
        content
            .environment(\.profileCardInk, ink)
            .modifier(ProfileCardColorScheme(ink: ink))
            .foregroundStyle(ink ?? .primary)
            .tint(ink)
            .background {
                GeometryReader { proxy in
                    let sample = ProfileCardSample(imageID: store.cardBackground.map(ObjectIdentifier.init),
                                                   size: proxy.size, zoom: store.cardZoom,
                                                   x: store.cardOffsetX, y: store.cardOffsetY,
                                                   blur: store.cardBlur, hidden: store.cardBackgroundHidden)
                    Color.clear
                        .onAppear { whiteInk = sample.usesWhiteInk(image: store.cardBackground) }
                        .onChange(of: sample) { value in whiteInk = value.usesWhiteInk(image: store.cardBackground) }
                }
            }
            .background {
                if rendersBackground, let image = store.cardBackground, !store.cardBackgroundHidden {
                    ProfileCardBackgroundView(image: image, zoom: store.cardZoom,
                                              x: store.cardOffsetX, y: store.cardOffsetY, blur: store.cardBlur)
                        .overlay((whiteInk ? Color.black : Color.white).opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if showsEditor {
                    Button { editing = true } label: {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ink ?? .primary)
                            .frame(width: 36, height: 36)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑卡片背景")
                    .padding(10)
                }
            }
            .sheet(isPresented: $editing) { ProfileCardBackgroundEditor(store: store) }
    }
}

extension View {
    func profileCardForeground<Style: ShapeStyle>(_ fallback: Style) -> some View {
        modifier(ProfileCardForeground(fallback: fallback))
    }

    func editableProfileCardBackground(_ platform: String, rendersBackground: Bool = true,
                                       cornerRadius: CGFloat = 26, showsEditor: Bool = true) -> some View {
        modifier(EditableProfileCardBackground(store: ProfileAppearanceStore.cardStore(for: platform),
                                              rendersBackground: rendersBackground, cornerRadius: cornerRadius,
                                              showsEditor: showsEditor))
    }
}
#endif

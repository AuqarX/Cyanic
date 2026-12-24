#if os(iOS)
import PhotosUI
import Observation
import SwiftUI
import UIKit

/// Custom avatar and card background for the profile card on the 我的 page.
@MainActor
@Observable
final class ProfileAppearanceStore {
    static let shared = ProfileAppearanceStore()

    private(set) var avatar: UIImage?
    private(set) var background: UIImage?
    /// Album picture for the Moumusic ID card, with the framing the user chose.
    private(set) var cardBackground: UIImage?
    var cardZoom: Double = 1 {
        didSet { UserDefaults.standard.set(cardZoom, forKey: "\(scope).profile.card.zoom") }
    }
    var cardOffsetX: Double = 0 {
        didSet { UserDefaults.standard.set(cardOffsetX, forKey: "\(scope).profile.card.x") }
    }
    var cardOffsetY: Double = 0 {
        didSet { UserDefaults.standard.set(cardOffsetY, forKey: "\(scope).profile.card.y") }
    }
    var nickname: String = UserDefaults.standard.string(forKey: "moumusic.profile.nickname") ?? "" {
        didSet { UserDefaults.standard.set(nickname.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "moumusic.profile.nickname") }
    }

    @ObservationIgnored private let scope: String
    var scopeName: String { scope }
    private static var platformStores: [String: ProfileAppearanceStore] = [:]

    static func cardStore(for platform: String) -> ProfileAppearanceStore {
        if platform == "moumusic" { return shared }
        if let store = platformStores[platform] { return store }
        let store = ProfileAppearanceStore(scope: platform)
        platformStores[platform] = store
        return store
    }

    var cardBlur: Double = 0 {
        didSet { UserDefaults.standard.set(cardBlur, forKey: "\(scope).profile.card.blur") }
    }
    var cardBackgroundHidden = false {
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

    /// 存储空间页「自定义资源」管理：删除本作用域的头像、
    /// 背景与资料卡背景图片（调用方负责确认与结果反馈）。
    func clearAllImages() {
        try? FileManager.default.removeItem(at: Self.url("avatar"))
        try? FileManager.default.removeItem(at: Self.url("background"))
        avatar = nil
        background = nil
        resetCardBackground()
    }

    /// 清除全部作用域的资料图片（含各平台资料卡背景文件）。
    static func clearAllStoresImages() {
        shared.clearAllImages()
        for store in platformStores.values {
            store.clearAllImages()
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
        if let children = try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: nil) {
            for child in children where child.lastPathComponent.hasPrefix("profile-")
                && child.pathExtension.lowercased() == "jpg" {
                try? FileManager.default.removeItem(at: child)
            }
        }
    }

    private static func url(_ name: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EchoMusic", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("profile-\(name).jpg")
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
            // 降采样后模糊（Coda 借鉴 #4）：1/3 分辨率
            // 渲染 + 半径/3 模糊栅格化再放大，编辑
            // 滑杆拖动时不再全卡实时滤波。
            let blurRadius = ProfileAppearanceStore.bounded(blur, in: 0...30)
            let downscale: CGFloat = blurRadius > 2 ? 3 : 1
            Image(uiImage: image)
                .resizable()
                .frame(width: width / downscale, height: height / downscale)
                .blur(radius: blurRadius / downscale, opaque: true)
                .drawingGroup()
                .scaleEffect(downscale)
                .position(x: proxy.size.width / 2 + horizontal * max(0, width - proxy.size.width) / 2,
                          y: proxy.size.height / 2 + vertical * max(0, height - proxy.size.height) / 2)
        }
        .clipped()
    }
}

struct ProfileCardBackgroundEditor: View {
    @Bindable var store: ProfileAppearanceStore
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
                        VStack(spacing: Theme.Spacing.lg) {
                            Image(systemName: "person.crop.circle.fill").font(.largeTitle)
                            Text("个人卡片预览").font(AppFont.font(.headline))
                            Text("昵称 · 关注 · 粉丝").font(AppFont.font(.caption)).profileCardForeground(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 180)
                        .editableProfileCardBackground(store.scopeName, cornerRadius: Theme.Radius.card, showsEditor: false)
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
                        .font(AppFont.font(.footnote)).foregroundStyle(.secondary)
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

/// Official membership badge for the profile card (fix170).
/// The tier comes from the plugin's official membership data
/// (membership name first, NetEase `vipType` as the fallback);
/// `assetName` names the bundled official badge artwork for
/// that tier. When the official artwork is not in the bundle
/// the card shows the tier name as plain text — never a
/// self-drawn crown/gold approximation passed off as the
/// platform's badge.
struct OfficialMembershipBadge: Equatable {
    let title: String
    let assetName: String?
    /// Official per-level badge image URL from the
    /// account's own membership response (NetEase
    /// `vipRights` iconUrl, fix173). Preferred over the
    /// bundled asset when present: it is the platform's
    /// own badge for this exact account and level.
    var iconURL: String? = nil

    /// NetEase tiers per the official paid-membership
    /// agreement （黑胶 SVIP / 黑胶 VIP / 畅听会员 / 听书会员）
    /// plus the 音乐包 line the App Store listing names.
    /// A plugin name outside the known tiers keeps its own
    /// name with no asset slot, so an unrecognised tier is
    /// never dressed in another tier's badge. With no name,
    /// an active `vipType` reads as 黑胶 VIP (the tier the
    /// profile field itself asserts).
    ///
    /// Level dimension (fix173): 黑胶 VIP / SVIP badges
    /// carry the membership level （壹…柒）. The account's
    /// own official iconUrl wins; otherwise the bundled
    /// per-level asset; otherwise the generic tier asset
    /// plus the level suffix as text.
    static func netease(
        name: String?, vipType: Int, isMember: Bool,
        level: Int? = nil, iconURL: String? = nil
    ) -> OfficialMembershipBadge? {
        guard isMember || vipType > 0 else { return nil }
        let raw = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = raw.replacingOccurrences(of: " ", with: "")
        let levelText = level.flatMap { (1...7).contains($0) ? Self.neteaseLevelText($0) : nil }
        func leveled(_ title: String, assetPrefix: String) -> OfficialMembershipBadge {
            if let iconURL, !iconURL.isEmpty {
                return OfficialMembershipBadge(
                    title: levelText.map { "\(title)·\($0)" } ?? title,
                    assetName: assetPrefix, iconURL: iconURL)
            }
            if let level, (1...7).contains(level) {
                return OfficialMembershipBadge(
                    title: "\(title)·\(Self.neteaseLevelText(level))",
                    assetName: "\(assetPrefix)\(level)")
            }
            return OfficialMembershipBadge(title: title, assetName: assetPrefix)
        }
        if compact.contains("SVIP") || compact.contains("黑胶SVIP") {
            return leveled("黑胶 SVIP", assetPrefix: "MembershipBadgeWySVIP")
        }
        if compact.contains("红胶") {
            return OfficialMembershipBadge(title: "红胶", assetName: "MembershipBadgeWyRedVinyl")
        }
        if compact.contains("豪华音乐包") {
            return OfficialMembershipBadge(title: "豪华音乐包", assetName: "MembershipBadgeWyLuxuryMusicPack")
        }
        if compact.contains("畅听") {
            return OfficialMembershipBadge(title: "畅听会员", assetName: "MembershipBadgeWyChangTing")
        }
        if compact.contains("听书") {
            return OfficialMembershipBadge(title: "听书会员", assetName: "MembershipBadgeWyTingShu")
        }
        if compact.contains("音乐包") {
            return OfficialMembershipBadge(title: "音乐包", assetName: "MembershipBadgeWyMusicPack")
        }
        if compact.contains("黑胶") || compact.uppercased().contains("VIP") {
            return leveled("黑胶 VIP", assetPrefix: "MembershipBadgeWyVIP")
        }
        if !raw.isEmpty {
            return OfficialMembershipBadge(title: raw, assetName: nil)
        }
        return leveled("黑胶 VIP", assetPrefix: "MembershipBadgeWyVIP")
    }

    private static func neteaseLevelText(_ level: Int) -> String {
        ["壹", "贰", "叁", "肆", "伍", "陆", "柒"][level - 1]
    }

    /// QQ tiers from the plugin membership name （豪华绿钻 /
    /// 绿钻 / 付费音乐包 line / 超级会员）. A known member
    /// with no tier name reads as 绿钻， the generic QQ
    /// membership the plugin's `isMember` asserts.
    ///
    /// Level dimension (fix173): the official lv-icon
    /// set carries Lv1…Lv9 (paid packs to Lv8); the
    /// SoundPower level picks the bundled per-level
    /// asset, clamped to the highest bundled level.
    static func qq(name: String?, isMember: Bool, level: Int? = nil) -> OfficialMembershipBadge? {
        guard isMember else { return nil }
        let raw = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = raw.replacingOccurrences(of: " ", with: "")
        func leveled(_ title: String, assetPrefix: String, maxLevel: Int) -> OfficialMembershipBadge {
            if let level, level > 0 {
                let clamped = min(level, maxLevel)
                return OfficialMembershipBadge(
                    title: "\(title) Lv\(level)",
                    assetName: "\(assetPrefix)\(clamped)")
            }
            return OfficialMembershipBadge(title: title, assetName: assetPrefix)
        }
        if compact.contains("超级会员") || compact.uppercased().contains("SVIP") {
            return leveled("超级会员", assetPrefix: "MembershipBadgeQQSuper", maxLevel: 9)
        }
        if compact.contains("豪华付费音乐包") {
            return leveled("豪华付费音乐包", assetPrefix: "MembershipBadgeQQLuxuryPaidMusicPack", maxLevel: 8)
        }
        if compact.contains("付费音乐包") {
            return leveled("付费音乐包", assetPrefix: "MembershipBadgeQQPaidMusicPack", maxLevel: 8)
        }
        if compact.contains("豪华绿钻") || compact.contains("绿钻豪华版") {
            return leveled("豪华绿钻", assetPrefix: "MembershipBadgeQQGreenDiamondLuxury", maxLevel: 9)
        }
        if compact.contains("绿钻") {
            return leveled("绿钻", assetPrefix: "MembershipBadgeQQGreenDiamond", maxLevel: 9)
        }
        if !raw.isEmpty {
            return OfficialMembershipBadge(title: raw, assetName: nil)
        }
        return leveled("绿钻", assetPrefix: "MembershipBadgeQQGreenDiamond", maxLevel: 9)
    }
}

struct ProfileCardMembershipBadge: View {
    let badge: OfficialMembershipBadge
    @Environment(\.profileCardInk) private var ink

    var body: some View {
        if let iconURL = badge.iconURL, let url = URL(string: iconURL) {
            // The account's own official badge image
            // (fix173): exact tier + level artwork from
            // the platform's membership response.
            CachedAsyncImage(url: url, animated: false, maxPixelSize: 192, contentMode: .fit) {
                badgeFallback
            }
            .frame(height: 20)
            .accessibilityLabel(badge.title)
        } else if let assetName = badge.assetName, UIImage(named: assetName) != nil {
            // Bundled official artwork for this tier.
            // The 畅听会员 wordmark is pale pink on
            // transparent (officially drawn for dark
            // member cards); on a light card it would
            // vanish, so that one tier sits on a dark
            // capsule (fix172 复核 M3).
            Image(assetName)
                .resizable()
                .scaledToFit()
                .frame(height: 20)
                .padding(.horizontal, assetName == "MembershipBadgeWyChangTing" ? 6 : 0)
                .padding(.vertical, assetName == "MembershipBadgeWyChangTing" ? 3 : 0)
                .background(
                    assetName == "MembershipBadgeWyChangTing"
                        ? Color.black.opacity(0.5) : Color.clear,
                    in: Capsule())
                .accessibilityLabel(badge.title)
        } else {
            badgeFallback
        }
    }

    @ViewBuilder
    private var badgeFallback: some View {
        if let assetName = badge.assetName, UIImage(named: assetName) != nil {
            Image(assetName)
                .resizable()
                .scaledToFit()
                .frame(height: 20)
                .accessibilityLabel(badge.title)
        } else {
            // No official artwork bundled for this tier yet:
            // the tier name as plain text, no drawn badge.
            Text(badge.title)
                .font(AppFont.font(size: 10, weight: .heavy))
                .foregroundStyle(ink ?? Color.primary)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.vertical, Theme.Spacing.xs)
                .background((ink ?? Color.primary).opacity(0.12), in: Capsule())
                .accessibilityLabel(badge.title)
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
    @Bindable var store: ProfileAppearanceStore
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
                            .compatGlass(interactive: true, flattenOnWallpaper: false, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑卡片背景")
                    .padding(Theme.Spacing.lg)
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
                                       cornerRadius: CGFloat = Theme.Radius.sheet, showsEditor: Bool = true) -> some View {
        modifier(EditableProfileCardBackground(store: ProfileAppearanceStore.cardStore(for: platform),
                                              rendersBackground: rendersBackground, cornerRadius: cornerRadius,
                                              showsEditor: showsEditor))
    }
}
#endif

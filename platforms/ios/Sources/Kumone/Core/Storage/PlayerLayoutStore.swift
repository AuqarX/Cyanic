import Foundation
import SwiftUI

#if os(iOS)
enum PlayerLayoutPart: String, CaseIterable, Identifiable {
    case artwork = "封面"
    case metadata = "歌曲信息"
    case lyrics = "歌词"
    case progress = "进度与音质"
    case volume = "音量"
    case controls = "播放控制"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .artwork: "photo"
        case .metadata: "text.alignleft"
        case .lyrics: "quote.bubble"
        case .progress: "timeline.selection"
        case .volume: "speaker.wave.2"
        case .controls: "playpause"
        }
    }
}

struct PlayerLayoutEntry: Codable, Equatable {
    var horizontalOffset: CGFloat = 0
    var verticalOffset: CGFloat = 0
    var scale: CGFloat = 1

    var isDefault: Bool {
        abs(horizontalOffset) < 0.01 && abs(verticalOffset) < 0.01 && abs(scale - 1) < 0.01
    }
}

@MainActor
final class PlayerLayoutStore: ObservableObject {
    static let shared = PlayerLayoutStore()

    @Published var lyricsScale: CGFloat {
        didSet {
            save()
        }
    }
    @Published var lyricsLineSpacing: CGFloat {
        didSet {
            save()
        }
    }
    @Published var lyricsCurrentLineFontSize: CGFloat {
        didSet {
            save()
        }
    }
    /// 未唱到 / 已唱完的歌词字号。
    @Published var lyricsInactiveLineFontSize: CGFloat {
        didSet {
            save()
        }
    }

    private struct LyricsLayout: Codable {
        var lyricsScale: CGFloat = 1
        var lyricsLineSpacing: CGFloat = 25
        var lyricsCurrentLineFontSize: CGFloat = 30
        var lyricsInactiveLineFontSize: CGFloat = 20

        init(lyricsScale: CGFloat = 1,
             lyricsLineSpacing: CGFloat = 25,
             lyricsCurrentLineFontSize: CGFloat = 30,
             lyricsInactiveLineFontSize: CGFloat = 20) {
            self.lyricsScale = lyricsScale
            self.lyricsLineSpacing = lyricsLineSpacing
            self.lyricsCurrentLineFontSize = lyricsCurrentLineFontSize
            self.lyricsInactiveLineFontSize = lyricsInactiveLineFontSize
        }

        /// 旧版本只存了前三项，缺的键要按默认值补齐，不能解码失败。
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            lyricsScale = try container.decodeIfPresent(CGFloat.self, forKey: .lyricsScale) ?? 1
            lyricsLineSpacing = try container.decodeIfPresent(CGFloat.self, forKey: .lyricsLineSpacing) ?? 25
            lyricsCurrentLineFontSize = try container.decodeIfPresent(CGFloat.self, forKey: .lyricsCurrentLineFontSize) ?? 30
            lyricsInactiveLineFontSize = try container.decodeIfPresent(CGFloat.self, forKey: .lyricsInactiveLineFontSize) ?? 20
        }
    }

    private static let storageKey = "moumusic.playerLyricsLayout.v1"
    private static let legacyStorageKey = "moumusic.playerComponentLayouts.v1"

    private init() {
        let defaults = UserDefaults.standard
        var layout = LyricsLayout()
        var migratedFromLegacy = false
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode(LyricsLayout.self, from: data) {
            layout = stored
        } else if let data = defaults.data(forKey: Self.legacyStorageKey),
                  let stored = try? JSONDecoder().decode([String: [String: PlayerLayoutEntry]].self, from: data) {
            let mode = defaults.string(forKey: "settings.nowPlayingMode") ?? NowPlayingMode.immersive.rawValue
            layout.lyricsScale = stored[mode]?[PlayerLayoutPart.lyrics.rawValue]?.scale ?? 1
            migratedFromLegacy = true
        }
        lyricsScale = min(max(layout.lyricsScale, CGFloat(0.72)), CGFloat(1.28))
        lyricsLineSpacing = min(max(layout.lyricsLineSpacing, CGFloat(0)), CGFloat(48))
        lyricsCurrentLineFontSize = min(max(layout.lyricsCurrentLineFontSize, CGFloat(20)), CGFloat(48))
        lyricsInactiveLineFontSize = min(max(layout.lyricsInactiveLineFontSize, CGFloat(12)), CGFloat(48))
        // Only write back when the stored value actually changed
        // (legacy migration or clamping); the common launch used
        // to re-encode and rewrite identical values in `init`.
        let clamped = lyricsScale != layout.lyricsScale
            || lyricsLineSpacing != layout.lyricsLineSpacing
            || lyricsCurrentLineFontSize != layout.lyricsCurrentLineFontSize
            || lyricsInactiveLineFontSize != layout.lyricsInactiveLineFontSize
        if migratedFromLegacy || clamped {
            save()
        }
        defaults.removeObject(forKey: Self.legacyStorageKey)
    }

    // Keep existing player modifiers neutral; the lyrics renderer reads the settings directly.
    func entry(for part: PlayerLayoutPart, mode: NowPlayingMode) -> PlayerLayoutEntry {
        PlayerLayoutEntry()
    }

    func reset() {
        lyricsScale = 1
        lyricsLineSpacing = 25
        lyricsCurrentLineFontSize = 30
        lyricsInactiveLineFontSize = 20
    }

    private func save() {
        let snapshot = LyricsLayout(
            lyricsScale: lyricsScale,
            lyricsLineSpacing: lyricsLineSpacing,
            lyricsCurrentLineFontSize: lyricsCurrentLineFontSize,
            lyricsInactiveLineFontSize: lyricsInactiveLineFontSize
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

struct PlayerLayoutEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = PlayerLayoutStore.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    layoutSlider("当前歌词大小", value: $store.lyricsCurrentLineFontSize, range: 20...48)
                    layoutSlider("非当前歌词大小", value: $store.lyricsInactiveLineFontSize, range: 12...48)
                    layoutSlider("歌词行距", value: $store.lyricsLineSpacing, range: 0...48)
                } header: {
                    Text("歌词布局")
                } footer: {
                    Text("当前歌词是正在唱的那一句；非当前歌词是还没唱到和已经唱完的句子。所有播放器模式共用这些设置。")
                }

                Section {
                    Button("还原默认歌词布局", role: .destructive) {
                        store.reset()
                    }
                }
            }
            .navigationTitle("自定义歌词布局")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func layoutSlider(
        _ title: String,
        value: Binding<CGFloat>,
        range: ClosedRange<CGFloat>,
        isScale: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: isScale ? "%.2f×" : "%.0f pt", Double(value.wrappedValue)))
                    .font(AppFont.font(.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }
}
#endif

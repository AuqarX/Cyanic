import SwiftUI

#if os(iOS)
// MeloXShared CustomLyricsSettingsSection 移植：Form Section 改为
// Echo 卡片等价呈现（MeloXSettingsCard），绑定与逻辑原样；
// 编辑器 sheet 保留 MeloX 的 grouped Form 形态。
struct CustomLyricsSettingsSection: View {
    @Bindable var settings: AppSettings
    @State private var editing: CustomLyricsSource?

    var body: some View {
        MeloXSettingsCard(title: "ui.lyrics.source.custom") {
            ForEach(settings.customLyrics.sources) { source in
                HStack {
                    Button {
                        // 抑制歌词源 Picker 的联动反馈，本动作自带更具体的文案。
                        FeedbackCenter.shared.settingFeedbackSuppressed = true
                        settings.customLyrics.selectedID = source.id
                        settings.lyricsSourcePreference = .custom
                        FeedbackCenter.shared.show("已选择歌词源「\(source.name)」", kind: .success)
                        Task { @MainActor in
                            FeedbackCenter.shared.settingFeedbackSuppressed = false
                        }
                    } label: {
                        HStack {
                            Text(source.name)
                            if settings.lyricsSourcePreference == .custom, settings.customLyrics.selected?.id == source.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button("ui.custom_lyrics.edit", systemImage: "pencil") { editing = source }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .frame(minHeight: 44)
            }
            Button("ui.custom_lyrics.add", systemImage: "plus") { editing = CustomLyricsSource() }
                .frame(minHeight: 44)
        }
        .sheet(item: $editing) { source in
            CustomLyricsEditor(original: source, settings: settings)
        }
    }
}

private struct CustomLyricsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CustomLyricsSource
    let settings: AppSettings

    init(original: CustomLyricsSource, settings: AppSettings) {
        _draft = State(initialValue: original)
        self.settings = settings
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("ui.custom_lyrics.name", text: $draft.name)
                Section {
                    TextField("ui.custom_lyrics.url", text: $draft.template, axis: .vertical)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                } footer: { Text("ui.custom_lyrics.format") }
                if settings.customLyrics.sources.contains(where: { $0.id == draft.id }) {
                    Button("ui.custom_lyrics.remove", role: .destructive) {
                        // 抑制歌词源 Picker 的联动反馈，本动作自带删除文案。
                        FeedbackCenter.shared.settingFeedbackSuppressed = true
                        settings.customLyrics.sources.removeAll { $0.id == draft.id }
                        if settings.customLyrics.sources.isEmpty, settings.lyricsSourcePreference == .custom {
                            settings.lyricsSourcePreference = .automatic
                        }
                        FeedbackCenter.shared.show("歌词源「\(draft.name)」已删除", kind: .success)
                        Task { @MainActor in
                            FeedbackCenter.shared.settingFeedbackSuppressed = false
                        }
                        dismiss()
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("ui.lyrics.source.custom")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("ui.common.cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("ui.common.done") {
                        // 抑制歌词源 Picker 的联动反馈，本动作自带保存文案。
                        FeedbackCenter.shared.settingFeedbackSuppressed = true
                        let isExisting = settings.customLyrics.sources.contains { $0.id == draft.id }
                        if let index = settings.customLyrics.sources.firstIndex(where: { $0.id == draft.id }) {
                            settings.customLyrics.sources[index] = draft
                        } else {
                            settings.customLyrics.sources.append(draft)
                        }
                        settings.customLyrics.selectedID = draft.id
                        settings.lyricsSourcePreference = .custom
                        FeedbackCenter.shared.show(
                            isExisting ? "歌词源「\(draft.name)」已保存" : "歌词源「\(draft.name)」已添加",
                            kind: .success
                        )
                        Task { @MainActor in
                            FeedbackCenter.shared.settingFeedbackSuppressed = false
                        }
                        dismiss()
                    }
                    .disabled(!draft.isValid)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 300)
        #endif
    }
}
#endif

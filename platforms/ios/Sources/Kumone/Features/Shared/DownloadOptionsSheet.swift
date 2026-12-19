#if os(iOS)
import SwiftUI

/// The download source picker (Coda `DownloadSourcePicker`):
/// automatic first (the preferred tier, or a named tier),
/// then one section per custom script with the same rows as
/// 音源优选. Downloads come only from the custom sources.
/// A batch shows only the automatic section.
struct DownloadOptionsSheet: View {
    let tracks: [Track]
    /// 作用范围说明（#137 C16）：批量下载只覆盖
    /// 页内搜索过滤后子集时明示，避免误以为下全单。
    var scopeNote: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var search: CodaChainCustomSourceSearch?

    private var isSingle: Bool { tracks.count == 1 }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(tracks.count == 1 ? tracks[0].name : "共 \(tracks.count) 首歌曲")
                        .font(AppFont.font(.headline))
                        .lineLimit(2)
                    if tracks.count == 1 {
                        Text(tracks[0].artistNames)
                            .font(AppFont.font(.footnote))
                            .foregroundStyle(.secondary)
                    }
                    if let scopeNote {
                        Text(scopeNote)
                            .font(AppFont.font(.footnote))
                            .foregroundStyle(.secondary)
                    }
                }
                automaticSection
                if isSingle, let search {
                    CustomSourceSections(
                        search: search, current: QualityPickerCurrentState(),
                        bestPin: search.bestPin,
                        switchingID: nil, failedRows: [:],
                        choose: { pin in
                            dismiss()
                            DownloadManager.shared.download(tracks[0], pin: pin)
                        })
                }
            }
            .navigationTitle("下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if isSingle, let search {
                    ToolbarItem(placement: .primaryAction) {
                        Button { search.start() } label: {
                            Label("查询其余", systemImage: "magnifyingglass")
                        }
                        .disabled(search.isSearching || !search.hasUnasked)
                    }
                }
            }
        }
        .task {
            if isSingle { search = CodaChainCustomSourceSearch(track: tracks[0]) }
        }
        .onDisappear { search?.cancel() }
        .presentationDetents([.medium, .large])
    }

    private var automaticSection: some View {
        Section {
            Button {
                dismiss()
                if isSingle {
                    DownloadManager.shared.download(
                        tracks[0], quality: DownloadManager.shared.preferredDownloadQuality)
                } else {
                    DownloadManager.shared.downloadBatch(
                        tracks, quality: DownloadManager.shared.preferredDownloadQuality)
                }
            } label: {
                SourceOptionLabel(
                    title: "自动选择音源",
                    detail: "期望音质 \(DownloadManager.shared.preferredDownloadQuality.unifiedName)",
                    isAvailable: true)
            }
            .buttonStyle(.plain)
            Menu {
                ForEach(AudioQuality.tiersLowToHigh.reversed(), id: \.self) { quality in
                    Button(quality.unifiedName) {
                        dismiss()
                        if isSingle {
                            DownloadManager.shared.download(tracks[0], quality: quality)
                        } else {
                            DownloadManager.shared.downloadBatch(tracks, quality: quality)
                        }
                    }
                }
            } label: {
                SourceOptionLabel(
                    title: "按指定音质自动选择", detail: "", isAvailable: true)
            }
        } footer: {
            Text("按音源列表顺序查找，与直接下载相同。")
        }
    }
}
#endif

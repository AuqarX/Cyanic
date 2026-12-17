#if os(iOS)
import Foundation
import SwiftUI

struct DownloadsView: View {
    private var player: PlayerService { PlayerService.shared }
    @Environment(\.dismiss) private var dismiss
    @StateObject private var downloads = DownloadManager.shared

    var body: some View {
        NavigationStack {
            Group {
                if !downloads.isLoaded {
                    // Manifest still being read off the main actor.
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if downloads.records.isEmpty && downloads.activeDownloads.isEmpty {
                    VStack(spacing: Theme.Spacing.xl) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 42))
                            .foregroundStyle(.secondary)
                        Text("暂无下载")
                            .font(AppFont.font(.headline))
                        Text("在歌曲列表或播放页的“更多操作”中选择下载")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else {
                    List {
                        if !downloads.activeDownloads.isEmpty {
                            Section("正在下载") {
                                ForEach(Array(downloads.activeDownloads.values)) { item in
                                    HStack(spacing: Theme.Spacing.xl) {
                                        CachedAsyncImage(url: item.track.album.picUrl?.resizedImageURL(128))
                                            .frame(width: 52, height: 52)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                                        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                                            Text(item.track.name)
                                                .lineLimit(1)
                                            Text("请求音质：\(item.requestedQuality.displayName)")
                                                .font(AppFont.font(.caption))
                                                .foregroundStyle(.secondary)
                                            if let fraction = item.fraction {
                                                ProgressView(value: fraction)
                                            } else {
                                                ProgressView()
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        if let fraction = item.fraction {
                                            Text("\(Int(fraction * 100))%")
                                                .font(AppFont.font(.caption).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }

                        ForEach(Array(downloads.records.enumerated()), id: \.element.id) { index, record in
                            Button {
                                // 队列为全部下载曲目，点中行按其
                                // 在完整列表中的位置起播。
                                player.play(
                                    tracks: downloads.records.map(\.track),
                                    source: .none, startAtIndex: index)
                                dismiss()
                            } label: {
                                HStack(spacing: Theme.Spacing.xl) {
                                    CachedAsyncImage(url: record.track.album.picUrl?.resizedImageURL(128))
                                        .frame(width: 52, height: 52)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                                        Text(record.track.name)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                    Text("\(record.track.artistNames) · \(AudioQuality.resolvedDisplayName(record.quality))")
                                            .font(AppFont.font(.caption))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "play.circle")
                                        .foregroundStyle(Theme.accent)
                                }
                            }
                            .buttonStyle(.plain)
                            .trackContextMenu(track: record.track) {
                                Button(role: .destructive) {
                                    downloads.delete(record)
                                    FeedbackCenter.shared.show("已删除下载", kind: .success)
                                } label: {
                                    Label("删除下载", systemImage: "trash")
                                }
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets { downloads.delete(downloads.records[index]) }
                            FeedbackCenter.shared.show("已删除下载", kind: .success)
                        }
                    }
                }
            }
            // 菜单前往专辑/艺人与预览头链接的导航承接。
            .appDestinations()
            .navigationTitle("下载管理")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
#endif

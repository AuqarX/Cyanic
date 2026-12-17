import SwiftUI

/// 全屏查看头像 / 封面时需要展示的图片。
struct PreviewImage: Identifiable {
    let id = UUID()
    let url: URL
    var title: String?

    init(url: URL, title: String? = nil) {
        self.url = url
        self.title = title
    }
}

#if os(iOS)
import Photos
import UIKit

/// 全屏查看头像 / 封面：双指或双击缩放，右上角保存到相册。
struct ImagePreviewViewer: View {
    let image: PreviewImage

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var isSaving = false
    @State private var showSaved = false
    @State private var showSaveFailed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CachedAsyncImage(url: image.url) {
                ProgressView().tint(.white)
            }
            .scaledToFit()
            .scaleEffect(scale)
            .offset(offset)
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        scale = min(max(lastScale * value, 1), 4)
                    }
                    .onEnded { _ in
                        lastScale = scale
                        if scale <= 1.01 {
                            withAnimation(Theme.Animation.springStandard) {
                                scale = 1
                                offset = .zero
                                lastOffset = .zero
                            }
                        }
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        guard scale > 1 else { return }
                        offset = CGSize(width: lastOffset.width + value.translation.width,
                                        height: lastOffset.height + value.translation.height)
                    }
                    .onEnded { value in
                        guard scale > 1 else {
                            if abs(value.translation.height) > 90 { dismiss() }
                            return
                        }
                        lastOffset = offset
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(Theme.Animation.springStandard) {
                    if scale > 1 {
                        scale = 1
                        lastScale = 1
                        offset = .zero
                        lastOffset = .zero
                    } else {
                        scale = 2.2
                        lastScale = 2.2
                    }
                }
            }

            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.pressable)

                    Spacer()

                    Button {
                        save()
                    } label: {
                        if isSaving {
                            ProgressView().tint(.white)
                                .frame(width: 36, height: 36)
                                .background(.white.opacity(0.16), in: Circle())
                        } else {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(.white.opacity(0.16), in: Circle())
                        }
                    }
                    .buttonStyle(.pressable)
                    .disabled(isSaving)
                    .accessibilityLabel("保存图片")
                }
                .padding(.horizontal, Theme.Spacing.page)
                .padding(.top, Theme.Spacing.lg)

                Spacer()

                if let title = image.title, !title.isEmpty {
                    Text(title)
                        .font(AppFont.font(.footnote))
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.bottom, Theme.Spacing.section)
                }
            }
        }
        .statusBarHidden()
        .alert("已保存到相册", isPresented: $showSaved) {
            Button("好", role: .cancel) {}
        }
        .alert("保存失败，请检查相册权限", isPresented: $showSaveFailed) {
            Button("好", role: .cancel) {}
        }
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            guard let (data, _) = try? await URLSession.shared.data(from: image.url),
                  let picture = UIImage(data: data) else {
                showSaveFailed = true
                return
            }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                showSaveFailed = true
                return
            }
            UIImageWriteToSavedPhotosAlbum(picture, nil, nil, nil)
            showSaved = true
        }
    }
}
#endif

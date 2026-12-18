import SwiftUI

/// Song comments are always read from NetEase. A non-NetEase track is matched
/// to its NetEase metadata record before comments are loaded or posted.
struct SongCommentsSheet: View {
    private enum Sort: String, CaseIterable, Identifiable {
        case hot
        case latest

        var id: String { rawValue }
        var title: String { self == .hot ? "热门评论" : "最新评论" }
    }

    let track: Track
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openLogin) private var openLogin
    @State private var hotComments: [DisplayComment] = []
    @State private var latestComments: [DisplayComment] = []
    /// 两段各自的加载失败标记（#137 F4-11）：一段
    /// 失败不拖垮另一段，选中段失败时明确提示
    /// 并给重试，不回退另一段数据冒充。
    @State private var hotLoadFailed = false
    @State private var latestLoadFailed = false
    @State private var sort: Sort = .hot
    @State private var isLoading = true
    @State private var error: String?
    @State private var retryToken = 0
    @State private var metadataNotice: String?
    @State private var neteaseSongID: Int?
    @State private var draft = ""
    @State private var canPost = false
    @State private var isPosting = false
    @State private var postStatusIsError = false
    @State private var backdropImage: PlatformImage?
    @State private var showWebComment = false
    @State private var needsWebComment = false

    /// 当前选中段的评论（#137 F4-11）：选中段为空
    /// 就如实为空，不再静默回退另一段数据造成
    /// 标签与内容脱钩；空段在界面明确提示。
    private var visibleComments: [DisplayComment] {
        sort == .hot ? hotComments : latestComments
    }

    private var visibleLoadFailed: Bool {
        sort == .hot ? hotLoadFailed : latestLoadFailed
    }

    private var otherSegmentHasComments: Bool {
        sort == .hot ? !latestComments.isEmpty : !hotComments.isEmpty
    }

    private var emptySegmentTitle: String {
        if hotComments.isEmpty, latestComments.isEmpty { return "暂无评论" }
        return sort == .hot ? "暂无热门评论" : "暂无最新评论"
    }

    private var emptySegmentDetail: String {
        if otherSegmentHasComments {
            return "另一排序下有评论，可切换上方分段查看"
        }
        return "这首歌还没有评论"
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("正在加载评论")
                } else if let error {
                    VStack(spacing: Theme.Spacing.xxl) {
                        emptyState(title: "评论加载失败",
                                   detail: ErrorStateView.friendlyPresentation(for: error).text,
                                   icon: "wifi.exclamationmark")
                        Button("重新加载") { retryToken += 1 }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    VStack(spacing: Theme.Spacing.none) {
                        // 系统液态玻璃分段滑块（与资料库/搜索分类同款）：
                        // 可点选可拖动、松手吸附，两段等宽。
                        // 加载成功后恒显示：选中段为空/失败
                        // 时用户仍可切换另一段（#137 F4-11）。
                        Picker("评论排序", selection: $sort) {
                            ForEach(Sort.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: sort) { _, _ in
                            #if os(iOS)
                            Haptics.selectionHaptic()
                            #endif
                        }
                        .padding(.horizontal)
                        .padding(.vertical, Theme.Spacing.lg)

                        if let metadataNotice {
                            Text(metadataNotice)
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal)
                        }

                        if visibleLoadFailed {
                            VStack(spacing: Theme.Spacing.xxl) {
                                emptyState(title: sort == .hot ? "热门评论加载失败" : "最新评论加载失败",
                                           detail: "请检查网络后重试",
                                           icon: "wifi.exclamationmark")
                                Button("重新加载") { retryToken += 1 }
                                    .buttonStyle(.borderedProminent)
                            }
                        } else if visibleComments.isEmpty {
                            emptyState(title: emptySegmentTitle,
                                       detail: emptySegmentDetail,
                                       icon: "text.bubble")
                        } else {
                        List(visibleComments) { comment in
                            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(comment.author ?? "匿名用户")
                                        .font(AppFont.font(.subheadline, weight: .medium))
                                    if let date = commentDate(comment.date) {
                                        Text(date)
                                            .font(AppFont.font(.caption))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("赞 \(comment.likedCount)")
                                        .font(AppFont.font(.caption))
                                        .foregroundStyle(.secondary)
                                }
                                Text(comment.content)
                                    .font(AppFont.font(.body))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, Theme.Spacing.xxl)
                            .padding(.vertical, Theme.Spacing.xl)
                            .liquidGlassSurface(cornerRadius: Theme.Radius.card)
                            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .animation(Theme.Animation.standard, value: sort)
                        }
                    }
                }
            }
            .navigationTitle("评论")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task(id: "\(track.playbackKey)-\(retryToken)") { await loadComments() }
        .refreshable { await refreshComments() }
        .presentationBackground { commentsBackdrop }
        .safeAreaInset(edge: .bottom, spacing: Theme.Spacing.none) {
            commentComposer
        }
        .presentationDetents([.medium, .large])
    }

    /// 沉浸模糊封面背景（与播放页同源封面，静态模糊一次）。
    private var commentsBackdrop: some View {
        Group {
            if let backdropImage {
                // 降采样后模糊（Coda 借鉴 #4）：1/4 分辨率
                // 渲染 + 半径 15 模糊栅格化再放大，等效
                // 半径 60 全屏实时模糊。
                GeometryReader { proxy in
                    Image(platformImage: backdropImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width / 4, height: proxy.size.height / 4)
                        .clipped()
                        .blur(radius: 15)
                        .drawingGroup()
                        .scaleEffect(4 * 1.2)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .overlay(Color.black.opacity(0.22))
            } else {
                Color.clear.background(Theme.Glass.staticMaterial)
            }
        }
        .ignoresSafeArea()
        .task(id: track.playbackKey) {
            guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
            backdropImage = await ImageCache.shared.image(for: url)
        }
    }

    private var commentComposer: some View {
        VStack(spacing: Theme.Spacing.sm) {
            if postStatusIsError {
                if needsWebComment, let songID = neteaseSongID {
                    Button {
                        showWebComment = true
                    } label: {
                        Label("用网易云网页版发表", systemImage: "safari.fill")
                            .font(AppFont.font(.subheadline, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(Theme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .sheet(isPresented: $showWebComment) {
                        NeteaseWebCommentSheet(songID: songID)
                    }
                }
            }

            if canPost {
                HStack(alignment: .bottom, spacing: Theme.Spacing.md) {
                    TextField("发表评论（网易云）", text: $draft, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, Theme.Spacing.xxl)
                        .padding(.vertical, Theme.Spacing.lg)
                        .liquidGlassSurface(cornerRadius: Theme.Radius.panel)

                    Button {
                        Task { await postComment() }
                    } label: {
                        if isPosting {
                            ProgressView()
                                .frame(width: 44, height: 44)
                        } else {
                            Image(systemName: "paperplane.fill")
                                .frame(width: 44, height: 44)
                        }
                    }
                    .foregroundStyle(.white)
                    .background(Theme.accent, in: Circle())
                    .buttonStyle(.plain)
                    .disabled(isPosting || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(isPosting || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                    .accessibilityLabel("发表评论")
                }
            } else {
                Button {
                    openLogin()
                } label: {
                    Label("登录网易云后发表评论", systemImage: "person.crop.circle.badge.plus")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .foregroundStyle(.primary)
                .liquidGlassSurface(cornerRadius: Theme.Radius.panel)
            }
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.vertical, Theme.Spacing.lg)
        .liquidGlassSurface(cornerRadius: Theme.Radius.sheet)
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.bottom, Theme.Spacing.md)
    }

    private func refreshComments() async {
        await loadComments()
        if error != nil || hotLoadFailed || latestLoadFailed {
            FeedbackCenter.shared.show("评论刷新失败", kind: .failure)
        } else {
            FeedbackCenter.shared.show("已刷新", kind: .success)
        }
    }

    private func loadComments() async {
        isLoading = true
        error = nil
        hotComments = []
        latestComments = []
        hotLoadFailed = false
        latestLoadFailed = false
        metadataNotice = nil
        postStatusIsError = false
        needsWebComment = false
        canPost = MeloXNeteaseDirectClient.shared.isLoggedIn

        do {
            let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
            let sourceIsNetease = source.isEmpty || source == "wy" || source == "netease" || source == "163"
            let neteaseID = try await resolveNeteaseSongID(sourceIsNetease: sourceIsNetease)
            neteaseSongID = neteaseID

            // 热门/最新各走各的请求（#137 F4-11）：
            // 热门段取 orderType=1 响应的置顶+热门
            // （口径与改前一致），最新段取 orderType=2
            // 响应的 comments。此前只发 orderType=1
            // 并把其 comments 标作最新——MeloX 原
            // 实现不带 orderType 时 comments 为最新
            // 序，但带 orderType=1 后是否仍为时间序
            // 未经接口实测；分开请求后每段排序只由
            // 自身 orderType 决定，不再跨段借数据。
            // 两段并发拉取，切换分段只换展示不重拉；
            // 一段失败只标记该段，两段全失败才整页报错。
            async let hotResponse = NeteaseAPI.comments(for: neteaseID, order: .hot)
            async let latestResponse = NeteaseAPI.comments(for: neteaseID, order: .latest)
            var hotError: Error?
            var latestError: Error?
            do {
                let response = try await hotResponse
                hotComments = uniqueComments((response.topComments + response.hotComments).map(DisplayComment.init))
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                hotError = error
            }
            do {
                let response = try await latestResponse
                latestComments = uniqueComments(response.comments.map(DisplayComment.init))
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                latestError = error
            }
            if let hotError, latestError != nil {
                throw hotError
            }
            hotLoadFailed = hotError != nil
            latestLoadFailed = latestError != nil
            if !sourceIsNetease {
                metadataNotice = "当前歌曲来自 \(LXCatalogPlatform.displayName(for: source))；评论和发表评论均使用网易云。"
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    private func resolveNeteaseSongID(sourceIsNetease: Bool) async throws -> Int {
        if let explicit = track.sourceMetadata["neteaseId"] ?? track.sourceMetadata["wyId"],
           let id = Int(explicit) {
            return id
        }
        if sourceIsNetease { return track.id }
        guard let match = try await NeteaseAPI.matchingSong(for: track, requireDuration: false) else {
            throw SongCommentsError.noMatchingSong
        }
        return match.id
    }

    private func postComment() async {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        guard let neteaseSongID else {
            postStatusIsError = true
            FeedbackCenter.shared.show("当前歌曲未匹配到网易云，暂时无法发表评论", kind: .failure)
            return
        }

        isPosting = true
        postStatusIsError = false
        defer { isPosting = false }

        do {
            try await NeteaseAPI.addComment(songID: neteaseSongID, content: content)
            draft = ""
            await loadComments()
            postStatusIsError = false
            needsWebComment = false
            FeedbackCenter.shared.show("评论已发送", kind: .success)
        } catch is CancellationError {
            return
        } catch {
            let message = error.localizedDescription
            let rejected = message.contains("更换设备") || message.contains("安全验证")
            needsWebComment = rejected
            postStatusIsError = true
            FeedbackCenter.shared.show(
                rejected ? "网易云拦截了第三方发表评论，请用下方网页版发表" : "发表失败：\(message)",
                kind: .failure)
            canPost = MeloXNeteaseDirectClient.shared.isLoggedIn
        }
    }

    private func uniqueComments(_ comments: [DisplayComment]) -> [DisplayComment] {
        var seen = Set<String>()
        return comments.filter { seen.insert($0.id).inserted }
    }

    private func commentDate(_ date: Date?) -> String? {
        guard let date else { return nil }
        return Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func emptyState(title: String, detail: String?, icon: String) -> some View {
        VStack(spacing: Theme.Spacing.lg) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(title).font(AppFont.font(.headline))
            if let detail {
                Text(detail)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.Spacing.huge)
    }
}

/// Comment value carried over from the retired LX comments client; kept
/// because DisplayComment still maps from it.
struct LXComment: Identifiable, Hashable {
    let id: String
    let content: String
    let author: String?
    let avatarURL: String?
    let likedCount: Int
    let date: Date?
}

private struct DisplayComment: Identifiable, Hashable {
    let id: String
    let content: String
    let author: String?
    let likedCount: Int
    let date: Date?

    init(_ comment: LXComment) {
        id = comment.id
        content = comment.content
        author = comment.author
        likedCount = comment.likedCount
        date = comment.date
    }

    init(_ comment: NeteaseAPI.CommentItem) {
        id = String(comment.id)
        content = comment.content
        author = comment.user?.nickname
        likedCount = comment.likedCount
        if let time = comment.time, time > 0 {
            date = Date(timeIntervalSince1970: TimeInterval(time) / 1000)
        } else {
            date = nil
        }
    }
}

private enum SongCommentsError: LocalizedError {
    case noMatchingSong

    var errorDescription: String? {
        "暂未找到对应的网易云歌曲，无法读取或发表评论。"
    }
}

import SwiftUI

/// Song comments route through `LXCatalogService` (stage 3 E2): a track
/// whose own platform has an active plugin reads that plugin's comments;
/// otherwise comments come from NetEase (a non-NetEase track is matched
/// to its NetEase record first), exactly as before.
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
    /// 评论路由状态（加载时现查 PluginManager 定路由）：
    /// 发表可用性、生效平台、是否插件路由、点赞/删除
    /// 能力。插件评论只读（无 commentChanges）时
    /// 发表入口隐藏。
    private enum PostingState: Equatable {
        case available
        case loginRequired
        case readOnly
    }
    @State private var postingState: PostingState = .loginRequired
    @State private var commentPlatform: LXCatalogPlatform = .wy
    @State private var usesPluginComments = false
    @State private var canLikeComments = false
    @State private var canDeleteComments = false
    /// 评论实际作用的曲目：自身平台插件路由时为原曲，
    /// 网易云匹配路时为匹配到的网易云曲目。
    @State private var commentTrack: Track?
    @State private var pluginLoginTarget: PluginLoginTarget?

    private var canPost: Bool { postingState == .available }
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
                                    if canLikeComments {
                                        Button {
                                            Task { await toggleLike(comment) }
                                        } label: {
                                            Text("赞 \(comment.likedCount)")
                                                .font(AppFont.font(.caption))
                                                .foregroundStyle(comment.liked ? Theme.accent : Color.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    } else {
                                        Text("赞 \(comment.likedCount)")
                                            .font(AppFont.font(.caption))
                                            .foregroundStyle(.secondary)
                                    }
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
                            .contextMenu {
                                if canDeleteComments, comment.isOwn {
                                    Button(role: .destructive) {
                                        Task { await deleteComment(comment) }
                                    } label: {
                                        Label("删除评论", systemImage: "trash")
                                    }
                                }
                            }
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
        .sheet(item: $pluginLoginTarget) { target in
            PluginLoginRouting.sheetContent(for: target)
        }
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

    @ViewBuilder
    private var commentComposer: some View {
        if postingState == .readOnly {
            // 插件评论只读（如 QQ 插件无发表能力）：隐藏发表入口。
            EmptyView()
        } else {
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
                    TextField(commentPlatform == .tx ? "发表评论（QQ 音乐）" : "发表评论（网易云）",
                              text: $draft, axis: .vertical)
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
                    if commentPlatform == .tx,
                       let target = PluginLoginRouting.target(for: .tx) {
                        pluginLoginTarget = target
                    } else {
                        openLogin()
                    }
                } label: {
                    Label(commentPlatform == .tx ? "登录 QQ 音乐后发表评论" : "登录网易云后发表评论",
                          systemImage: "person.crop.circle.badge.plus")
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

        do {
            let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
            let sourceIsNetease = source.isEmpty || source == "wy" || source == "netease" || source == "163"
            let trackIsQQ = source == "tx" || source == "qq" || source == "qqmusic"

            // 评论路由现查（阶段3 E2）：曲目自身平台插件
            // 活跃时走该插件评论（C 入口内分发）；QQ 无
            // 插件或非账号平台曲目走现行网易云匹配路
            // （匹配到的网易云曲目再经 C 入口，网易云
            // 插件活跃时自动走插件评论）。
            var resolvedTrack = track
            var routePlatform: LXCatalogPlatform = .wy
            if trackIsQQ, PluginManager.shared.platform(for: .qq) != nil {
                routePlatform = .tx
            } else if sourceIsNetease {
                routePlatform = .wy
            } else {
                resolvedTrack = try await matchedNeteaseTrack()
                routePlatform = .wy
            }

            do {
                try await loadSegments(for: resolvedTrack, routePlatform: routePlatform)
            } catch {
                // QQ 插件评论失败（无评论能力或抛错）：按读
                // 路径回退现行网易云匹配路一次，不整页报错。
                guard routePlatform == .tx else { throw error }
                resolvedTrack = try await matchedNeteaseTrack()
                routePlatform = .wy
                try await loadSegments(for: resolvedTrack, routePlatform: routePlatform)
            }

            commentTrack = resolvedTrack
            commentPlatform = routePlatform
            neteaseSongID = routePlatform == .wy ? resolvedTrack.id : nil
            applyPostingState(routePlatform: routePlatform)

            if (routePlatform == .wy && !sourceIsNetease)
                || (routePlatform == .tx && !trackIsQQ) {
                metadataNotice = routePlatform == .wy
                    ? "当前歌曲来自 \(LXCatalogPlatform.displayName(for: source))；评论和发表评论均使用网易云。"
                    : "当前歌曲来自 \(LXCatalogPlatform.displayName(for: source))；评论和发表评论均使用 QQ 音乐。"
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    /// 热门/最新两段并发拉取（#137 F4-11）：切换分段
    /// 只换展示不重拉；一段失败只标记该段，两段全
    /// 失败才抛错。热门段取入口 hotComments、最新段
    /// 取 comments，与改前两请求口径一致。
    private func loadSegments(for commentTrack: Track,
                              routePlatform: LXCatalogPlatform) async throws {
        let ownUserID = routePlatform == .wy
            ? (PluginManager.shared.platform(for: .netease)?.activeUserID ?? "")
            : (PluginManager.shared.platform(for: .qq)?.activeUserID ?? "")
        async let hotResponse = LXCatalogService.comments(track: commentTrack, sort: .hot)
        async let latestResponse = LXCatalogService.comments(track: commentTrack, sort: .newest)
        var hotError: Error?
        var latestError: Error?
        do {
            let page = try await hotResponse
            hotComments = uniqueComments(page.hotComments.map {
                DisplayComment($0, ownUserID: ownUserID)
            })
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            hotError = error
        }
        do {
            let page = try await latestResponse
            latestComments = uniqueComments(page.comments.map {
                DisplayComment($0, ownUserID: ownUserID)
            })
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            latestError = error
        }
        if let hotError, latestError != nil {
            throw hotError
        }
        hotLoadFailed = hotError != nil
        latestLoadFailed = latestError != nil
    }

    /// 依生效路由定发表/点赞/删除状态：插件路由看
    /// descriptor 能力与会话（无 commentChanges 即
    /// 只读隐藏发表入口）；内置网易云路看账号门面。
    private func applyPostingState(routePlatform: LXCatalogPlatform) {
        let provider: MusicProvider = routePlatform == .wy ? .netease : .qq
        if let plugin = PluginManager.shared.platform(for: provider) {
            usesPluginComments = true
            canLikeComments = plugin.hasCapability("coda.comments@1", "likeComment")
            canDeleteComments = plugin.hasCapability("coda.comments@1", "deleteComment")
            if !plugin.descriptor.has(.commentChanges) {
                postingState = .readOnly
            } else if !plugin.hasSession {
                postingState = .loginRequired
            } else {
                postingState = .available
            }
        } else {
            usesPluginComments = false
            canLikeComments = false
            canDeleteComments = false
            postingState = AccountStore.shared.isLoggedIn ? .available : .loginRequired
        }
    }

    /// 非网易云曲目匹配网易云曲目（现行评论路）：经
    /// 目录入口的匹配搜索（网易云插件活跃时自动走
    /// 插件搜索），匹配不到抛原有错误文案。
    private func matchedNeteaseTrack() async throws -> Track {
        guard let match = await LXCatalogService.matchingTrack(track, on: "wy") else {
            throw SongCommentsError.noMatchingSong
        }
        return match
    }

    private func postComment() async {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        guard let commentTrack else {
            postStatusIsError = true
            FeedbackCenter.shared.show("当前歌曲未匹配到网易云，暂时无法发表评论", kind: .failure)
            return
        }

        isPosting = true
        postStatusIsError = false
        defer { isPosting = false }

        do {
            try await LXCatalogService.postComment(track: commentTrack, content: content)
            draft = ""
            await loadComments()
            postStatusIsError = false
            needsWebComment = false
            FeedbackCenter.shared.show("评论已发送", kind: .success)
        } catch is CancellationError {
            return
        } catch {
            let message = error.localizedDescription
            postStatusIsError = true
            if usesPluginComments {
                // 写路径不回退内置/网页版（阶段3 切换语义）。
                needsWebComment = false
                FeedbackCenter.shared.show("发表失败：\(message)", kind: .failure)
            } else {
                let rejected = message.contains("更换设备") || message.contains("安全验证")
                needsWebComment = rejected
                FeedbackCenter.shared.show(
                    rejected ? "网易云拦截了第三方发表评论，请用下方网页版发表" : "发表失败：\(message)",
                    kind: .failure)
            }
            applyPostingState(routePlatform: commentPlatform)
        }
    }

    private func toggleLike(_ comment: DisplayComment) async {
        guard let commentTrack else { return }
        let target = !comment.liked
        applyLike(commentID: comment.id, liked: target, delta: target ? 1 : -1)
        do {
            try await LXCatalogService.likeComment(
                track: commentTrack, commentID: comment.id, liked: target)
        } catch {
            applyLike(commentID: comment.id, liked: !target, delta: target ? -1 : 1)
            FeedbackCenter.shared.show(
                "操作失败：\(error.localizedDescription)", kind: .failure)
        }
    }

    private func applyLike(commentID: String, liked: Bool, delta: Int) {
        func update(_ list: [DisplayComment]) -> [DisplayComment] {
            list.map { item in
                guard item.id == commentID else { return item }
                var item = item
                item.liked = liked
                item.likedCount = max(0, item.likedCount + delta)
                return item
            }
        }
        hotComments = update(hotComments)
        latestComments = update(latestComments)
    }

    private func deleteComment(_ comment: DisplayComment) async {
        do {
            guard let commentTrack else { return }
            try await LXCatalogService.deleteComment(track: commentTrack, commentID: comment.id)
            hotComments.removeAll { $0.id == comment.id }
            latestComments.removeAll { $0.id == comment.id }
            FeedbackCenter.shared.show("评论已删除", kind: .success)
        } catch {
            FeedbackCenter.shared.show(
                "删除失败：\(error.localizedDescription)", kind: .failure)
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
    var likedCount: Int
    var liked: Bool = false
    var isOwn: Bool = false
    let date: Date?

    init(_ comment: LXComment) {
        id = comment.id
        content = comment.content
        author = comment.author
        likedCount = comment.likedCount
        date = comment.date
    }

    init(_ comment: PluginComment, ownUserID: String) {
        id = comment.id
        content = comment.content
        author = comment.user.nickname.isEmpty ? nil : comment.user.nickname
        likedCount = comment.likedCount
        liked = comment.liked
        isOwn = !ownUserID.isEmpty && comment.user.id == ownUserID
        date = comment.time.timeIntervalSince1970 > 0 ? comment.time : nil
    }
}

private enum SongCommentsError: LocalizedError {
    case noMatchingSong

    var errorDescription: String? {
        "暂未找到对应的网易云歌曲，无法读取或发表评论。"
    }
}

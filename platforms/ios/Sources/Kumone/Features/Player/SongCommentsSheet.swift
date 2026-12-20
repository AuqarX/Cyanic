import SwiftUI

/// Song comments (fix173 rework).
///
/// Routing: a track whose own platform has an active
/// plugin reads that platform's comments — NetEase
/// through the plugin (hot/latest/post/like/delete/
/// reply), QQ through the host official read side
/// (latest H5 endpoint + hot musicu list, floor replies
/// inline; the QQ plugin merges both sorts into one
/// list and cannot page them apart). Other tracks match
/// to their NetEase record first. QQ has no plugin
/// write capability, so its composer is an explicit
/// read-only note, never a fake post box or a false
/// "please log in".
///
/// Login-state alignment (fix173): the posting state is
/// computed only after the account bridge has restored
/// the plugin session for the route platform, and write
/// calls re-push the session first — a signed-in user
/// no longer meets a stale "login to comment" prompt
/// from a session that had not landed yet.
struct SongCommentsSheet: View {
    private enum Sort: String, CaseIterable, Identifiable {
        case hot
        case latest

        var id: String { rawValue }
        var title: String { self == .hot ? "热门评论" : "最新评论" }
        var pluginSort: PluginCommentSort { self == .hot ? .hot : .newest }
    }

    private struct SegmentState {
        var entries: [DisplayComment] = []
        var total = 0
        var hasMore = false
        var nextOffset = 0
        var beforeCursor: Double = 0
        var settled = false
        var failed = false
        var loadingMore = false
    }

    let track: Track
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openLogin) private var openLogin
    @State private var segments: [Sort: SegmentState] = [.hot: SegmentState(), .latest: SegmentState()]
    @State private var sort: Sort = .hot
    @State private var isLoading = true
    @State private var error: String?
    @State private var retryToken = 0
    @State private var metadataNotice: String?
    @State private var draft = ""
    @State private var replyTarget: DisplayComment?

    private enum PostingState: Equatable {
        case available
        case loginRequired
        case readOnly
    }
    @State private var postingState: PostingState = .loginRequired
    @State private var commentPlatform: LXCatalogPlatform = .wy
    @State private var canLikeComments = false
    @State private var canDeleteComments = false
    @State private var commentTrack: Track?
    @State private var pluginLoginTarget: PluginLoginTarget?
    @State private var isPosting = false
    @State private var backdropImage: PlatformImage?
    @State private var pluginUnavailable = false

    private var canPost: Bool { postingState == .available }
    private var visible: SegmentState { segments[sort] ?? SegmentState() }
    private var otherSegmentHasComments: Bool {
        segments[sort == .hot ? .latest : .hot]?.entries.isEmpty == false
    }

    private var emptySegmentTitle: String {
        let hotEmpty = segments[.hot]?.entries.isEmpty ?? true
        let latestEmpty = segments[.latest]?.entries.isEmpty ?? true
        if hotEmpty, latestEmpty { return "暂无评论" }
        return sort == .hot ? "暂无热门评论" : "暂无最新评论"
    }

    private var emptySegmentDetail: String {
        otherSegmentHasComments ? "另一排序下有评论，可切换上方分段查看" : "这首歌还没有评论"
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
                        if pluginUnavailable {
                            NavigationLink(value: Destination.pluginManager) {
                                Text("去插件管理")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        Button("重新加载") { retryToken += 1 }
                            .buttonStyle(.bordered)
                    }
                } else {
                    VStack(spacing: Theme.Spacing.none) {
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
                        .padding(.top, Theme.Spacing.lg)

                        if visible.total > 0 {
                            Text("共 \(visible.total) 条评论")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal)
                                .padding(.top, Theme.Spacing.sm)
                        }
                        if let metadataNotice {
                            Text(metadataNotice)
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal)
                                .padding(.top, Theme.Spacing.sm)
                        }

                        if visible.failed && visible.entries.isEmpty {
                            VStack(spacing: Theme.Spacing.xxl) {
                                emptyState(title: sort == .hot ? "热门评论加载失败" : "最新评论加载失败",
                                           detail: "请检查网络后重试",
                                           icon: "wifi.exclamationmark")
                                Button("重新加载") { retryToken += 1 }
                                    .buttonStyle(.borderedProminent)
                            }
                        } else if visible.entries.isEmpty {
                            emptyState(title: emptySegmentTitle,
                                       detail: emptySegmentDetail,
                                       icon: "text.bubble")
                        } else {
                            commentList
                        }
                    }
                }
            }
            .appDestinations()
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
        .onChange(of: pluginLoginTarget) { _, target in
            // Login sheet dismissed: re-align the posting
            // state with the (possibly new) session.
            if target == nil {
                Task { await alignPostingState() }
            }
        }
    }

    private var commentList: some View {
        List {
            ForEach(visible.entries) { comment in
                commentRow(comment)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .onAppear {
                        if comment.id == visible.entries.last?.id {
                            Task { await loadMore() }
                        }
                    }
            }
            if visible.hasMore {
                HStack(spacing: Theme.Spacing.md) {
                    if visible.loadingMore { ProgressView() }
                    Text(visible.loadingMore ? "正在加载更多…" : "加载更多")
                        .font(AppFont.font(.subheadline))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .listRowBackground(Color.clear)
                .onAppear { Task { await loadMore() } }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .animation(Theme.Animation.standard, value: sort)
    }

    @ViewBuilder
    private func commentRow(_ comment: DisplayComment) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                CachedAsyncImage(url: comment.avatarURL?.resizedImageURL(128), maxPixelSize: 128) {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(.tertiary)
                }
                .frame(width: 36, height: 36)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(comment.author ?? "匿名用户")
                        .font(AppFont.font(.subheadline, weight: .medium))
                        .lineLimit(1)
                    HStack(spacing: Theme.Spacing.sm) {
                        if let date = commentDate(comment.date) {
                            Text(date)
                        }
                        if let location = comment.location, !location.isEmpty {
                            Text(location)
                        }
                    }
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer()
                if canLikeComments {
                    Button {
                        Task { await toggleLike(comment) }
                    } label: {
                        Label("\(comment.likedCount)", systemImage: comment.liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                            .font(AppFont.font(.caption))
                            .foregroundStyle(comment.liked ? Theme.accent : Color.secondary)
                    }
                    .buttonStyle(.plain)
                } else {
                    Label("\(comment.likedCount)", systemImage: "hand.thumbsup")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            Text(comment.content)
                .font(AppFont.font(.body))
                .fixedSize(horizontal: false, vertical: true)
            if let replyTo = comment.replyTo {
                VStack(alignment: .leading, spacing: 2) {
                    Text("@\(replyTo.nickname)")
                        .font(AppFont.font(.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(replyTo.content)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                .padding(Theme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            }
            if !comment.replies.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    ForEach(comment.replies) { reply in
                        HStack(alignment: .top, spacing: Theme.Spacing.md) {
                            CachedAsyncImage(url: reply.avatarURL?.resizedImageURL(96), maxPixelSize: 96) {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable().scaledToFit().foregroundStyle(.tertiary)
                            }
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(reply.author ?? "匿名用户")
                                    .font(AppFont.font(.caption, weight: .semibold))
                                Text(reply.content)
                                    .font(AppFont.font(.subheadline))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: Theme.Spacing.none)
                            if reply.likedCount > 0 {
                                Label("\(reply.likedCount)", systemImage: "hand.thumbsup")
                                    .font(AppFont.font(.caption))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(.leading, Theme.Spacing.xxl)
                .padding(.vertical, Theme.Spacing.sm)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.primary.opacity(0.12))
                        .frame(width: 2)
                }
            }
            if canPost {
                Button {
                    replyTarget = comment
                } label: {
                    Label("回复", systemImage: "arrowshape.turn.up.left")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Spacing.xxl)
        .padding(.vertical, Theme.Spacing.xl)
        .liquidGlassSurface(cornerRadius: Theme.Radius.card)
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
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

    /// 沉浸模糊封面背景（与播放页同源封面，静态模糊一次）。
    private var commentsBackdrop: some View {
        Group {
            if let backdropImage {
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
            // 插件无写能力（QQ 评论）：明确只读呈现，
            // 不假装可发、也不误报未登录。
            Text(commentPlatform == .tx
                ? "QQ 音乐评论暂不支持在 Cyanic 内发表"
                : "当前平台评论为只读")
                .font(AppFont.font(.caption))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 40)
                .liquidGlassSurface(cornerRadius: Theme.Radius.panel)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.bottom, Theme.Spacing.md)
        } else {
            VStack(spacing: Theme.Spacing.sm) {
                if canPost {
                    if let replyTarget {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text("回复 @\(replyTarget.author ?? "匿名用户")")
                                .font(AppFont.font(.caption))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button {
                                self.replyTarget = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("取消回复")
                        }
                    }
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
                        if let target = PluginLoginRouting.target(for: commentPlatform) {
                            pluginLoginTarget = target
                        } else {
                            dismiss()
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

    // MARK: - Loading

    private func refreshComments() async {
        await loadComments()
        let anyFailed = segments.values.contains { $0.failed && $0.entries.isEmpty }
        if error != nil || anyFailed {
            FeedbackCenter.shared.show("评论刷新失败", kind: .failure)
        } else {
            FeedbackCenter.shared.show("已刷新", kind: .success)
        }
    }

    private func loadComments() async {
        isLoading = true
        error = nil
        segments = [.hot: SegmentState(), .latest: SegmentState()]
        metadataNotice = nil
        pluginUnavailable = false
        replyTarget = nil

        do {
            let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
            let sourceIsNetease = source.isEmpty || source == "wy" || source == "netease" || source == "163"
            let trackIsQQ = source == "tx" || source == "qq" || source == "qqmusic"

            var resolvedTrack = track
            var routePlatform: LXCatalogPlatform = .wy
            if trackIsQQ {
                // QQ comments read through the host official
                // read side (fix173), which needs no QQ
                // plugin: the plugin only gates posting.
                routePlatform = .tx
            } else if sourceIsNetease {
                routePlatform = .wy
            } else {
                guard PluginManager.shared.platform(for: .netease) != nil else {
                    throw SongCommentsError.pluginUnavailable
                }
                resolvedTrack = try await matchedNeteaseTrack()
                routePlatform = .wy
            }
            if routePlatform == .wy,
               PluginManager.shared.platform(for: .netease) == nil {
                throw SongCommentsError.pluginUnavailable
            }

            do {
                try await loadSegments(for: resolvedTrack, routePlatform: routePlatform)
            } catch {
                guard routePlatform == .tx else { throw error }
                resolvedTrack = try await matchedNeteaseTrack()
                routePlatform = .wy
                try await loadSegments(for: resolvedTrack, routePlatform: routePlatform)
            }

            commentTrack = resolvedTrack
            commentPlatform = routePlatform
            await alignPostingState()

            if (routePlatform == .wy && !sourceIsNetease)
                || (routePlatform == .tx && !trackIsQQ) {
                metadataNotice = routePlatform == .wy
                    ? "当前歌曲来自 \(LXCatalogPlatform.displayName(for: source))；评论和发表评论均使用网易云。"
                    : "当前歌曲来自 \(LXCatalogPlatform.displayName(for: source))；评论和发表评论均使用 QQ 音乐。"
            }
        } catch is CancellationError {
            return
        } catch {
            pluginUnavailable = (error as? SongCommentsError) == .pluginUnavailable
                || (error as? LXCatalogError) == .platformUnavailable
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    /// 两段首屏并发拉取：热门取 hotComments、最新取
    /// comments；后续分页按段续拉（loadMore）。
    private func loadSegments(for commentTrack: Track,
                              routePlatform: LXCatalogPlatform) async throws {
        async let hotLoad: Void = loadSegmentPage(.hot, track: commentTrack, routePlatform: routePlatform, reset: true)
        async let latestLoad: Void = loadSegmentPage(.latest, track: commentTrack, routePlatform: routePlatform, reset: true)
        _ = await (hotLoad, latestLoad)
        let hotFailed = segments[.hot]?.failed ?? false
        let latestFailed = segments[.latest]?.failed ?? false
        if hotFailed, latestFailed {
            throw SongCommentsError.loadFailed
        }
    }

    private func loadMore() async {
        guard let commentTrack, visible.hasMore, !visible.loadingMore else { return }
        await loadSegmentPage(sort, track: commentTrack, routePlatform: commentPlatform, reset: false)
    }

    /// 一页续拉：网易云最新段带 beforeTime 游标（末条
    /// 时间毫秒）稳定分页，热门段与 QQ 两段按 offset
    /// 分页；全程按评论 id 去重。
    @MainActor
    private func loadSegmentPage(
        _ segment: Sort, track: Track,
        routePlatform: LXCatalogPlatform, reset: Bool
    ) async {
        var state = segments[segment] ?? SegmentState()
        if reset { state = SegmentState() }
        guard !state.loadingMore else { return }
        if !reset, !state.hasMore { return }
        state.loadingMore = true
        segments[segment] = state
        let ownUserID = routePlatform == .wy
            ? (PluginManager.shared.platform(for: .netease)?.activeUserID ?? "")
            : (PluginManager.shared.platform(for: .qq)?.activeUserID ?? "")
        do {
            let page = try await LXCatalogService.comments(
                track: track, sort: segment.pluginSort,
                offset: state.nextOffset, limit: 25,
                before: state.beforeCursor)
            guard !Task.isCancelled else {
                // 取消时复位续拉标志（fix173 复核）：
                // 直接返回会让该段 loadingMore 永久为
                // true、续拉被守卫挡死。
                state.loadingMore = false
                segments[segment] = state
                return
            }
            let raw = segment == .hot ? page.hotComments : page.comments
            var seen = Set(state.entries.map(\.id))
            let fresh = raw.map { DisplayComment($0, ownUserID: ownUserID) }
                .filter { seen.insert($0.id).inserted }
            state.entries += fresh
            state.total = page.total
            state.nextOffset += raw.count
            if let last = raw.last, last.time.timeIntervalSince1970 > 0 {
                state.beforeCursor = last.time.timeIntervalSince1970 * 1_000
            }
            state.hasMore = page.hasMore && !raw.isEmpty
            state.failed = false
        } catch is CancellationError {
            state.loadingMore = false
            segments[segment] = state
            return
        } catch {
            state.failed = true
            state.hasMore = false
        }
        state.loadingMore = false
        state.settled = true
        segments[segment] = state
    }

    /// 发表状态对齐（fix173）：先等账号桥把插件会话
    /// 恢复到位再判定，宿主账号态与插件会话态不再
    /// 脱节；无写能力 → 只读（明确呈现），有写能力
    /// 且会话在场 → 可发，会话不在场 → 登录引导。
    @MainActor
    private func alignPostingState() async {
        let provider: MusicProvider = commentPlatform == .wy ? .netease : .qq
        _ = await PluginAccountBridge.shared.restoreDerivedSession(for: provider)
        guard let plugin = PluginManager.shared.platform(for: provider) else {
            canLikeComments = false
            canDeleteComments = false
            postingState = .readOnly
            return
        }
        canLikeComments = plugin.hasCapability("coda.comments@1", "likeComment")
        canDeleteComments = plugin.hasCapability("coda.comments@1", "deleteComment")
        if !plugin.descriptor.has(.commentChanges) {
            postingState = .readOnly
        } else if plugin.hasSession {
            plugin.repushSession()
            postingState = .available
        } else {
            postingState = .loginRequired
        }
    }

    private func matchedNeteaseTrack() async throws -> Track {
        guard let match = await LXCatalogService.matchingTrack(track, on: "wy") else {
            throw SongCommentsError.noMatchingSong
        }
        return match
    }

    // MARK: - Writing

    private func postComment() async {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        guard let commentTrack else {
            FeedbackCenter.shared.show("当前歌曲未匹配到网易云，暂时无法发表评论", kind: .failure)
            return
        }
        isPosting = true
        defer { isPosting = false }
        do {
            try await LXCatalogService.postComment(
                track: commentTrack, content: content,
                replyingTo: replyTarget?.id)
            draft = ""
            replyTarget = nil
            await loadComments()
            FeedbackCenter.shared.show("评论已发送", kind: .success)
        } catch is CancellationError {
            return
        } catch {
            if (error as? PluginPlatformError) == .authRequired {
                // 会话确实失效：重新对齐状态后给准确
                // 提示，不把能力/网络问题误报成未登录。
                await alignPostingState()
                FeedbackCenter.shared.show(
                    postingState == .loginRequired
                        ? "登录已过期，请重新登录后发表评论"
                        : "发表失败：\(error.localizedDescription)",
                    kind: .failure)
            } else {
                FeedbackCenter.shared.show(
                    "发表失败：\(error.localizedDescription)", kind: .failure)
            }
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
        for key in segments.keys {
            segments[key]?.entries = (segments[key]?.entries ?? []).map { item in
                guard item.id == commentID else { return item }
                var item = item
                item.liked = liked
                item.likedCount = max(0, item.likedCount + delta)
                return item
            }
        }
    }

    private func deleteComment(_ comment: DisplayComment) async {
        do {
            guard let commentTrack else { return }
            try await LXCatalogService.deleteComment(track: commentTrack, commentID: comment.id)
            for key in segments.keys {
                if var segment = segments[key] {
                    segment.entries.removeAll { $0.id == comment.id }
                    segments[key] = segment
                }
            }
            FeedbackCenter.shared.show("评论已删除", kind: .success)
        } catch {
            FeedbackCenter.shared.show(
                "删除失败：\(error.localizedDescription)", kind: .failure)
        }
    }

    private func commentDate(_ date: Date?) -> String? {
        guard let date else { return nil }
        return Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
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

private struct DisplayComment: Identifiable, Hashable {
    struct ReplyTo: Hashable {
        var nickname: String
        var content: String
    }

    let id: String
    let content: String
    let author: String?
    let avatarURL: String?
    let location: String?
    var likedCount: Int
    var liked: Bool = false
    var isOwn: Bool = false
    let date: Date?
    let replyTo: ReplyTo?
    let replies: [DisplayComment]

    init(_ comment: PluginComment, ownUserID: String) {
        id = comment.id
        content = comment.content
        author = comment.user.nickname.isEmpty ? nil : comment.user.nickname
        avatarURL = comment.user.avatarURL
        location = comment.location
        likedCount = comment.likedCount
        liked = comment.liked
        isOwn = !ownUserID.isEmpty && comment.user.id == ownUserID
        date = comment.time.timeIntervalSince1970 > 0 ? comment.time : nil
        if let nickname = comment.replyToNickname, let content = comment.replyToContent {
            replyTo = ReplyTo(nickname: nickname, content: content)
        } else {
            replyTo = nil
        }
        replies = comment.replies.map { DisplayComment($0, ownUserID: ownUserID) }
    }
}

private enum SongCommentsError: LocalizedError, Equatable {
    case noMatchingSong
    case pluginUnavailable
    case loadFailed

    var errorDescription: String? {
        switch self {
        case .noMatchingSong:
            return "暂未找到对应的网易云歌曲，无法读取或发表评论。"
        case .pluginUnavailable:
            return "网易云插件未启用，评论不可用。"
        case .loadFailed:
            return "评论读取失败，请检查网络后重试。"
        }
    }
}

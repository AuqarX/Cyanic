import SwiftUI

/// Song comments, embedded in the player page
/// (fix239 rework, user spec 2026-12-22): the old
/// half/full sheet UI is deleted. Opening comments
/// moves the artwork/title header to the top exactly
/// like the lyrics state, the playback controls fade
/// out in the same transaction, the comments fade
/// in below the header, and the four secondary
/// function buttons stay put. Closing reverses the
/// fade. Data routing and write logic are unchanged
/// from the sheet era (fix173/fix184):
///
/// Routing: a track whose own platform has an active
/// plugin reads that platform's comments — NetEase
/// through the plugin (hot/latest/post/like/delete/
/// reply), QQ through the host official read side
/// (latest H5 endpoint + hot musicu list, floor replies
/// inline; the QQ plugin merges both sorts into one
/// list and cannot page them apart). Other tracks match
/// to their NetEase record first. QQ writes go through
/// the host official write channel (fix184: post /
/// reply / praise / delete), gated on the host QQ
/// session, never a fake post box or a false
/// "please log in".
///
/// Login-state alignment (fix173): the posting state is
/// computed only after the account bridge has restored
/// the plugin session for the route platform, and write
/// calls re-push the session first — a signed-in user
/// no longer meets a stale "login to comment" prompt
/// from a session that had not landed yet.
struct SongCommentsView: View {
    private enum Sort: String, CaseIterable, Identifiable {
        case hot
        case latest

        var id: String { rawValue }
        /// 紧凑胶囊切换条文案（fix239 用户规格）。
        var title: String { self == .hot ? "热门" : "最新" }
        var fullTitle: String { self == .hot ? "热门评论" : "最新评论" }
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
        /// Bumped on every reset load; an in-flight
        /// loadMore from an older generation must not
        /// overwrite the refreshed segment (fix184
        /// review L4).
        var loadGeneration = 0
    }

    let track: Track
    @Environment(\.openLogin) private var openLogin
    @Environment(\.openURL) private var openURL
    @State private var segments: [Sort: SegmentState] = [.hot: SegmentState(), .latest: SegmentState()]
    @State private var sort: Sort = .hot
    @State private var isLoading = true
    @State private var error: String?
    @State private var retryToken = 0
    @State private var metadataNotice: String?
    @State private var draft = ""
    @State private var replyTarget: DisplayComment?
    @FocusState private var composerFocused: Bool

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
    /// playbackKey of the track the current segments
    /// were loaded for (fix184 review L1). Compared
    /// against the view's own track, never against
    /// the resolved comment track: matched routes
    /// resolve to a different platform record whose
    /// playbackKey never equals the playing track's.
    @State private var loadedSourceKey: String?
    @State private var pluginLoginTarget: PluginLoginTarget?
    @State private var isPosting = false
    @State private var pluginUnavailable = false
    @State private var showsPluginManager = false
    /// fix246: last load ended by cancellation (pull
    /// released / view churn) — never toast failure.
    @State private var lastLoadCancelled = false
    /// fix246: per-segment outcome of the last load,
    /// so refresh judges the visible segment.
    @State private var lastSegmentSucceeded: [Sort: Bool] = [:]

    /// 当前登录音乐平台头像（fix239 规格：回复框
    /// 框首）。直读单例（@Observable，body 内读
    /// 即追踪），不依赖环境注入链。
    private var account = AccountStore.shared
    private var qqMusic = QQMusicSessionStore.shared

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
        otherSegmentHasComments ? "另一排序下有评论，可切换上方胶囊查看" : "这首歌还没有评论"
    }

    private var composerAvatarURL: String? {
        commentPlatform == .tx ? qqMusic.avatarURL : (commentPlatform == .qs ? PluginManager.shared.platform(for: .qishui)?.sessionProfile?.avatarUrl : account.profile?.avatarUrl)
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.none) {
            header
            content
            commentComposer
        }
        .task(id: "\(track.playbackKey)-\(retryToken)") { await loadComments() }
        .onAppear { FeedbackCenter.shared.topClearance = 76 }
        .onDisappear { FeedbackCenter.shared.topClearance = 0 }
        .sheet(item: $pluginLoginTarget) { target in
            PluginLoginRouting.sheetContent(for: target)
        }
        .sheet(isPresented: $showsPluginManager) {
            NavigationStack {
                PluginManagerView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showsPluginManager = false }
                        }
                    }
            }
        }
        .onChange(of: pluginLoginTarget) { _, target in
            // Login sheet dismissed: re-align the posting
            // state with the (possibly new) session.
            if target == nil {
                Task { await alignPostingState() }
            }
        }
    }

    /// 「歌曲评论」标题与热门/最新紧凑液态玻璃胶囊
    /// 并排，其下灰色小字评论来源（fix239 规格）。
    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                Text("歌曲评论")
                    .font(AppFont.font(.title2, weight: .bold))
                    .foregroundStyle(.white)
                Spacer(minLength: Theme.Spacing.none)
                sortCapsule
            }
            Text("评论来源：\(commentPlatform.displayName)")
                .font(AppFont.font(.caption))
                .foregroundStyle(.white.opacity(0.55))
            if let metadataNotice {
                Text(metadataNotice)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .padding(.top, Theme.Spacing.xl)
        .padding(.bottom, Theme.Spacing.md)
    }

    private var sortCapsule: some View {
        HStack(spacing: Theme.Spacing.micro) {
            ForEach(Sort.allCases) { item in
                Button {
                    guard sort != item else { return }
                    withAnimation(Theme.Animation.standard) {
                        sort = item
                    }
                    #if os(iOS)
                    Haptics.selectionHaptic()
                    #endif
                } label: {
                    Text(item.title)
                        .font(AppFont.font(.subheadline, weight: sort == item ? .semibold : .regular))
                        .foregroundStyle(.white.opacity(sort == item ? 1 : 0.65))
                        .padding(.horizontal, Theme.Spacing.xxl)
                        .frame(height: 30)
                        .background(
                            sort == item ? Color.white.opacity(0.28) : Color.clear,
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(sort == item ? .isSelected : [])
            }
        }
        .padding(3)
        .compatGlass(interactive: true, in: Capsule())
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            VStack(spacing: Theme.Spacing.lg) {
                ProgressView()
                    .tint(.white)
                Text("正在加载评论")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error {
            VStack(spacing: Theme.Spacing.xxl) {
                emptyState(title: "评论加载失败",
                           detail: ErrorStateView.friendlyPresentation(for: error).text,
                           icon: "wifi.exclamationmark")
                if pluginUnavailable {
                    Button("去插件管理") { showsPluginManager = true }
                        .buttonStyle(.borderedProminent)
                }
                Button("重新加载") { retryToken += 1 }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visible.failed && visible.entries.isEmpty {
            VStack(spacing: Theme.Spacing.xxl) {
                emptyState(title: "\(sort.fullTitle)加载失败",
                           detail: "请检查网络后重试",
                           icon: "wifi.exclamationmark")
                Button("重新加载") { retryToken += 1 }
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visible.entries.isEmpty {
            emptyState(title: emptySegmentTitle,
                       detail: emptySegmentDetail,
                       icon: "text.bubble")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            commentList
        }
    }

    private var commentList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.none) {
                ForEach(Array(visible.entries.enumerated()), id: \.element.id) { index, comment in
                    commentRow(comment)
                        .onAppear {
                            if comment.id == visible.entries.last?.id {
                                Task { await loadMore() }
                            }
                        }
                    if index < visible.entries.count - 1 {
                        halfDivider
                    }
                }
                if visible.hasMore {
                    HStack(spacing: Theme.Spacing.md) {
                        if visible.loadingMore {
                            ProgressView().tint(.white)
                        }
                        Text(visible.loadingMore ? "正在加载更多…" : "加载更多")
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .onAppear { Task { await loadMore() } }
                }
            }
            .animation(Theme.Animation.standard, value: sort)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await refreshComments() }
    }

    /// 行间分割线（fix239 规格）：起点与头像对齐
    /// （行左缘），终点到评论行宽的一半。
    private var halfDivider: some View {
        GeometryReader { proxy in
            Rectangle()
                .fill(Color.white.opacity(0.18))
                .frame(width: proxy.size.width / 2, height: 0.5)
        }
        .frame(height: 0.5)
    }

    @ViewBuilder
    private func commentRow(_ comment: DisplayComment) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                CachedAsyncImage(url: comment.avatarURL?.resizedImageURL(128), maxPixelSize: 128) {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable().scaledToFit().foregroundStyle(.white.opacity(0.35))
                }
                .frame(width: 40, height: 40)
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(comment.author ?? "匿名用户")
                        .font(AppFont.font(.subheadline, weight: .semibold))
                        .foregroundStyle(.white)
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
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                }
                Spacer(minLength: Theme.Spacing.none)
                likeButton(comment)
            }
            Text(comment.content)
                .font(AppFont.font(.body))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            if let replyTo = comment.replyTo {
                VStack(alignment: .leading, spacing: 2) {
                    Text("@\(replyTo.nickname)")
                        .font(AppFont.font(.caption, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(replyTo.content)
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(3)
                }
                .padding(Theme.Spacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            }
            if !comment.replies.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                    ForEach(comment.replies) { reply in
                        replyRow(reply)
                    }
                }
                .padding(.leading, Theme.Spacing.xxl)
                .padding(.vertical, Theme.Spacing.sm)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.white.opacity(0.14))
                        .frame(width: 2)
                }
            }
            if canPost {
                Button {
                    replyTarget = comment
                    composerFocused = true
                } label: {
                    HStack(spacing: Theme.Spacing.xs) {
                        Image(systemName: "arrowshape.turn.up.left")
                        Text("回复")
                    }
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, Theme.Spacing.xl)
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

    @ViewBuilder
    private func replyRow(_ reply: DisplayComment) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            CachedAsyncImage(url: reply.avatarURL?.resizedImageURL(96), maxPixelSize: 96) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().scaledToFit().foregroundStyle(.white.opacity(0.35))
            }
            .frame(width: 24, height: 24)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(reply.author ?? "匿名用户")
                    .font(AppFont.font(.caption, weight: .semibold))
                    .foregroundStyle(.white)
                Text(reply.content)
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.white.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.none)
            if canLikeComments || reply.likedCount > 0 {
                likeButton(reply)
            }
            if canPost {
                Button {
                    replyTarget = reply
                    composerFocused = true
                } label: {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("回复")
            }
        }
        .contextMenu {
            if canDeleteComments, reply.isOwn {
                Button(role: .destructive) {
                    Task { await deleteComment(reply) }
                } label: {
                    Label("删除评论", systemImage: "trash")
                }
            }
        }
    }

    /// 点赞键与点赞数贴近（fix239 规格，间距 4pt）。
    @ViewBuilder
    private func likeButton(_ comment: DisplayComment) -> some View {
        if canLikeComments {
            Button {
                Task { await toggleLike(comment) }
            } label: {
                HStack(spacing: Theme.Spacing.xs) {
                    Image(systemName: comment.liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                    Text(comment.likedCount.formatted(.number))
                }
                .font(AppFont.font(.caption))
                .foregroundStyle(comment.liked ? Theme.accent : Color.white.opacity(0.65))
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: "hand.thumbsup")
                Text(comment.likedCount.formatted(.number))
            }
            .font(AppFont.font(.caption))
            .foregroundStyle(.white.opacity(0.65))
        }
    }

    /// 胖胶囊回复框（fix239 规格）：框首当前登录
    /// 音乐平台头像、占位「爱评论的人，运气不会
    /// 差」，右侧发送玻璃球（纸飞机为用户图案抠图
    /// 透明底，base64 内嵌——推送通道只走文本，
    /// 二进制资产入不了仓）。
    @ViewBuilder
    private var commentComposer: some View {
        VStack(spacing: Theme.Spacing.sm) {
            if canPost, let replyTarget {
                HStack(spacing: Theme.Spacing.sm) {
                    Text("回复 @\(replyTarget.author ?? "匿名用户")")
                        .font(AppFont.font(.caption))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                    Spacer(minLength: Theme.Spacing.none)
                    Button {
                        self.replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消回复")
                }
            }
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                composerCapsule
                sendBall
            }
        }
        .padding(.top, Theme.Spacing.md)
        .padding(.bottom, Theme.Spacing.sm)
    }

    @ViewBuilder
    private var composerCapsule: some View {
        HStack(spacing: Theme.Spacing.md) {
            composerAvatar
            if canPost {
                TextField(
                    "",
                    text: $draft,
                    prompt: Text(composerPlaceholder)
                        .foregroundStyle(.white.opacity(0.55)),
                    axis: .vertical
                )
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(AppFont.font(.body))
                .foregroundStyle(.white)
                .tint(.white)
                .focused($composerFocused)
            } else if postingState == .readOnly {
                // 平台无写能力：明确只读呈现，不假装
                // 可发、也不误报未登录。
                Text("当前平台评论为只读")
                    .font(AppFont.font(.body))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Button {
                    if let target = PluginLoginRouting.target(for: commentPlatform) {
                        pluginLoginTarget = target
                    } else {
                        openLogin()
                    }
                } label: {
                    Text("登录\(commentPlatform.displayName)后发表评论")
                        .font(AppFont.font(.body))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, Theme.Spacing.md)
        .padding(.trailing, Theme.Spacing.xxl)
        .frame(minHeight: 52)
        .compatGlass(interactive: true, in: Capsule())
    }

    @ViewBuilder
    private var composerAvatar: some View {
        if let composerAvatarURL {
            CachedAsyncImage(url: composerAvatarURL.resizedImageURL(128), maxPixelSize: 128) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().scaledToFit().foregroundStyle(.white.opacity(0.35))
            }
            .frame(width: 34, height: 34)
            .clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle.fill")
                .resizable().scaledToFit()
                .foregroundStyle(.white.opacity(0.35))
                .frame(width: 34, height: 34)
        }
    }

    private var sendBall: some View {
        Button {
            Task { await postComment() }
        } label: {
            Group {
                if isPosting {
                    ProgressView()
                        .tint(.white)
                } else if let icon = Self.sendIcon {
                    Image(platformImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 52, height: 52)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .compatGlass(interactive: true, in: Circle())
        .disabled(!canPost || isPosting
            || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .opacity(canPost && !isPosting
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 1 : 0.45)
        .accessibilityLabel("发表评论")
    }

    /// 输入框占位：回复态显示回复目标，取消回复后
    /// 恢复规格占位（fix239）。
    private var composerPlaceholder: String {
        if let replyTarget {
            return "回复 @\(replyTarget.author ?? "匿名用户")…"
        }
        return "爱评论的人，运气不会差"
    }

    private func emptyState(title: String, detail: String?, icon: String) -> some View {
        VStack(spacing: Theme.Spacing.lg) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(.white.opacity(0.5))
            Text(title)
                .font(AppFont.font(.headline))
                .foregroundStyle(.white)
            if let detail {
                Text(detail)
                    .font(AppFont.font(.caption))
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(Theme.Spacing.huge)
    }

    /// 发送纸飞机（用户 2026-12-22 图案抠图透明
    /// 底，160px PNG base64 内嵌，解码一次缓存）。
    private static let sendIcon: PlatformImage? = {
        let base64 =
            "iVBORw0KGgoAAAANSUhEUgAAAKAAAACgCAYAAACLz2ctAAAnaUlEQVR42u2dW5Ac53Xff93TM7uLJQACIkgCIGlQBAXeSZHiRZdQ" +
            "1NWKZVlxLrZlWbbjXCpJ+TWVlzzm1RU9pJKHOHJS5dhluxTTpuKQVERRFBmFlEGKd4qkKF4AEgQBkAAWi93Zmek8nPOlz5z5umew" +
            "O7M7s5ivamqBvcx09/f/zjn/c00Y3UrMK2W6Jmnl+rL/zkfxQdmIAYiCL5nu6UStxAEvGRUAkxG+Vz6iz5mu9ZWEg+zvhgMwUWma" +
            "motbGdWpma4NkYh1g5cO0BrG/g5TMqWRE5IANWMLTtdk2YC5gi2P7F9noyWgJRhtd5G5SsQrgA8Du4EZZ1NM1/iCbwlYAI4B7wCH" +
            "VKMlEeHSWQtJyYYA4KTELtgDfBL4LHAbsFUvtj0lJmNp51lwnQTeBl4GDgL/F3gtArJkrQQlWyXoUgOmttoHlwPb9GK2ANcBnwLu" +
            "AfZN93ni1n4VItuBC4BngTO696eAt1QqWkycsyRcjRSqqTpdMRdwCfB7wB1GPO9UUO4FGu6kTcnJeBOOsE4D7wGHgeNmb38MfAs4" +
            "or9X19eyCqSRSsA20FQJmCm4Pgr8CnCns/MS8zfTNVkrVbNpq2owu6e7gZ8ADxssNFezz9k5norEUHCA64GPq613Dd3OZ8+YOlMJ" +
            "ODGr1sfDcQD4DdVwjwLPl+AlHxYA/ZvnwEXAZ4B/CvwCMB+h5okR0dM1+UQlfN0KfBW4WcF6GPjAgDVfLdKrSEdQrQ0F3D16EZ8A" +
            "5vT3zhoxnEcY1nRNHuDahnA21e5vALMqhFrqtlnRnzdLpOaqABh0fmb+f4UC7+tq+13ggJrq+6ZMExEmmYgkbl+D3y8zuEmVbO5T" +
            "IXRSiUvHCK1ktSo4MTZfYLt7VeJ9Se2+mp6MFVWzWcWJmkrByQait+lXdL8vVkk4AyyqNHyRIlSXVtn9/QDoVe8ngX8I3DKg+saI" +
            "8JGl9EzXyICXluyz38sU8ft+GTgBvKIAtD7jgSVgGVovB74IfF7FbWC2NbUHBgHydE2+9AumW033tGVcNh8HXgceQSInq3LDJA6I" +
            "25R2fwpxNM9TZLu0KyRh29mZUwBOHgBj++jXigKwoYLpNuUIjwE/RWLK1h7s9CMhmfPjXAn8M+AfqbGZGd1eKyEZNoui5k7U9DUZ" +
            "Ly9IYhIxpqa3Ah/Rry8hCQ0YgtoZxAZMKDJcLlDJd0B/FjzesyXgCwwoM5LyfTVOp2ty1hywwwmkTmTPA/iW9GfzipWTip2O86T0" +
            "VcHeYGwowx0kw7mDxAMzigTGQ8B9SGZFx5yCgb3l07Uuqtam3jeQyNYvqdstqNqWst20gpTkBjdZBXHpAWBiVGe4qG1KPlYc4gc1" +
            "UJvAE8CfA0+Z956CbrxXA7gd2IUkmjQqGDH0ZsQHTXmZSsEFY5J1Ed3MUWnrLtmLRDs+g6TkNCvsPmvvNfR7Lyn4vouk8ixO93Vi" +
            "1pIKjPuQFKw7VCLWjF3ogwzBxmspHi4EvqB/80MkvzCnO4m5C8ENh/B7gP8FvKvgWVYQ5pFXS38e/r8MfBNJVrjIXNw0NX8yVHIQ" +
            "NLt0D78Z2d9WCRaa+vNFxc7fKJashmwEHGRGP3tUXgTcgHi6gw2QR3R/4k7OB+qI/C5FlkSKJKm2GFItwXSNbAUCuYjkAr6ne/lR" +
            "4GolJmkFBsL/5/R1k2LJf0ZexYKrjMsYYQlxwqPAXwPfA550+n7F2JjTNb7LFyLlupf/XiXZr6p5llT4CPvhpoeExIjBEpJ6XcV8" +
            "O+Z9UjU2H1LboWW+v6JiebomSxU3FGRHgO/ov79oSGYMgB4nJ+l1wf1/cKcVFDkYlP1Q7GOC7xvWnFl9P10TCcAgpFoqYOoR8lmF" +
            "ixUqitqzCiDNGPAklKdbJ+6CZiNqd+p2mUxV3DRCKEGczEkfrWgxhMOR7zfTY0x6ppL2QXdqyMtppdptunPGpuCbbBBaYtJBAgun" +
            "Kcpr0z777CVp1++mxOt6Q+JhUiLtcsOcU9XxryH+vmMUmTIj7aw0XSMHn+2O0FG3yk+AVylCb74cM4lIwkYJ4U3SCtQOYreF32si" +
            "FfQ/UzdMe1AWNF0TIQED4XgfCam+TRGY6FcPnDhBl3sJGFttupvP5BXEI6wmUhPSKfuw6ZpYKYjhAWcpAhKrAXOPeMwjUq9Nt+PZ" +
            "Jw546VhHQi8fUqNzNdJ0usaPBft9C4VIO+jNI0gqpGeLeFpXXlXD0eojVu0JqSNtHPYjwWcb80uZFqafy6ZXEb/1duKndDumtyLR" +
            "kNDtwmq7MiETwrTtGHvOSih1P/KQmDcPEnAvErDeMZV6awZgWmIWbZRJE/Zzp+7xZQaAAUdl5lpI0YsenqyP7u+Xs2cl4BzSsuEC" +
            "8/2pK2awzbWb1Sk5vOvdWyd31wXiB9ytex38vP0kYEavw7pHAsYkVmdAJps4W3CeIrXL1gdPQRiXdjXzfJp9nnd4nq11BKEF2CxF" +
            "uh19DorFWFoiUfOqovHOgA/RX8RlSOeE1JGZqUqOa4+2M9IDKP0rodu/uh6rZSTyXn3lffbf15WscI5lmTEkl9l0qTOQ55AOWWeQ" +
            "rJg3zN/XmaZjWRuv45hhqEC8DcnD6zj3x/NIlVnbEYR8BNdYczbnPuDvAndRlORSYqva61pBMqTOlmErqxCdS0iRsW3LVSZKQ6PK" +
            "7cDdaie8C7xJdwVda6p2o5Vn4dkfQCoQb6K7sHsZ+GOkKeRiBCSjAmD4/23AN5QBb6U3DIfzfKDXfAh4QXEUJbiZk2D2Zo4jKfUf" +
            "Qvo824CybblgLzxTpvRRpID9NSRsc0oBnY/w5E4iydiu0i7Yz/foa3fkfY4AzwDPIRGJTsQlNorDshW4Ufd01ki22L1ZAJ5C2vs+" +
            "gYRnLQ/oWKPWi8YArBaSDdtECpN2mD/0Bem+L2BNH+5e/fvXzImeOY8AaBv6xLpD3Il0lv0C8HdUxV1NkW+XmK9bFZh1fZ5nzLMe" +
            "Fsmzzagy3cOPIDmANzuTy2vEtrvenwF/gTSxPGb2Py9TwV6vH9OTVlO1ut8YwnnJgw6nowZcpQDsIPHDFymaW54vzSpzJ/XqZoPm" +
            "Vdp9naJ+NuxJ2xGBGlKd9hX92x+ohoLhznoJtmlTr2M30owqCBLbFass8hHwcwJJXPiZwQfeDMsqiEUAyzuqPgNYWn0euO2CP4f0" +
            "C/lN4AHgcWOQ1gd4v0kmGZ5FdpD6mv26sbvVTNkR8T7YROBl1RozFM3gdwM/pzffci0H2gIwdL+6EqmK/LBxE9Upj9Z0zN63kWzo" +
            "KpfNQCw4ochyrlewH4yKtcXn+4DfUdvwHWVyGDfNZi1Qt2HIUOx9g7LJO1SqXBTxt6URX5tNjWsrkLeqlGkPSRL6kQszer13UhQi" +
            "tSo+y5oNIXOm7zVlFf6pgOQVNSb3KBuacz6prOQmls3D3A18Wg3oXN0zTcew8wmWeraXYpvuutldCrTLkZkpn1aWmxk/Wcv4+7x6" +
            "szZ56Ea6he7JA2sBoGfjM6ruD1AUpycVvty2uXbUNn0aKWRqGmBGIzxlrTly8zCOIQUpR9UovcmolxXisUt/atEN+G0F8n9Rdoz5" +
            "vdYEkpPUOYqX6Y4ebVNy8QVVY3v0OWROclDinvFCwQJ8WAkeNfc5u4BfU/PgBiccahHA+iL1l3R/A/u1ap1BAWjXaSUQx/VEXKlS" +
            "MHPSK5aiBUV4aQ74mBrfLyrDXjAPssPkRUs6dFeHBVXbUGJxPfA5pKnnRUZi2IOb0r+NcSAwgZ2eNra0ZZbJGiRgEABzemi+6K53" +
            "lvJmlRi78SDS0OAdc92lJlY/G9Ay3uNIdKOlJ/o6Y+M06e2s4E9vWPuAf6Ab9AOK4nU/e2wc7UJLMpIICcjUZrpdbbTL9NB9yEkc" +
            "GwWpemYhlalh/LCzal8tOttrLU5pfwC20t0rKDaw0H5WE8mEf0MBeLxk788JgJ2IZ/xR9UE11D+UDfAhDWczzqhU2Kfff5eih9yk" +
            "qOCya7wU+GXga0ZiNCJEo36OgLeq+aQ+r7ZT26tVyT7Na4ezz2sR7ZTT3YavqeD7ntr5SURL9NX/Vb8zS5HXdUIf4E79/naKVmwx" +
            "RpY4mzFTEF6kv79Md3d1e6rHTerZQqu2YbbXqm13F/D3VPXOqzprGAJRRRh8R4JgX9b16/tq3D+kgmCB7pqMziqknhUMc+ps/izS" +
            "A/xiZ5umEduvZq7zaeDbagMuM2DEa5BBNQF49oT9HxW5XwN+lyI5cVkfWKMEyPZGaurk3KY3/21D3dNBTs86u1MSJzHQTfqGqtyW" +
            "mhVXRSReRm+oKga+tiGAmQPrU8B/VPv5A6N9Wqx+5p8F7V51l31GvRaJ8XL0S7tKVZM9p7Z93s/2OxcA2puc1X8f1deF6tO6WkE0" +
            "61hTEtlI62nfpQbvcSRx4Qkkhthi41O4EroHtQTVucVI/DvUr3edA1Irct+1iufrHdi5PodA4JaA7wP3UyQj1FlblrSXbFep9Lve" +
            "OdGrXDyBeBxFkg58yK3vWuu84IPAf1JS8mWKTNll45Tux74y3cglVef3qzq24Zv2OpKSmjssK+azA5O/Rg/PjUjuI85mWjG+1CqC" +
            "FyR8FlFxP0Hm9H6g9/+wIR75GrRD4va/oSTpenq7WJVNSc+Nh+Rpvc4f0t3/ZyBSdC4AzM0HBJXyDvAnivwbdGPyPm6FlCKrIrT4" +
            "34t0Vk/UmH1yA/2CHQeoxADzI3rYQnhqi7GPvctkUNvS22+pqrGHgD9V1RbGoCVOK63WpOiYZ3+RHqqbnOSKJU/kdE9JfV/NsT9B" +
            "4v250xz5IKd9NSdoxpz0phrE84aczNGddFk2Ib1pVNuMbmhw65ygSOEa5cgvqyKTCNHYrtLhdop0qVvUdq2bg1nVTd5LrdSpwJY6" +
            "5l9QG+9xdf4/pc9giaLlScbaknoz59jejbRcu0v3LnWumVg6mXW8/zUS518xTvnOuVzMalwQTWfnvave75eAf6MbFvxkHcrnkfim" +
            "NZcjiQsX64n/sWNso4gbp8SzlAMZOAD8utqqO1X1NtzfN5xU6+dXzZ1xfwx4UNlt6L1yKHKf7TUSs9gz3K3gO0B3AVHVmC4782OR" +
            "7uSJcwqtrtYGDJsUEg+W1T+4qI7YC9WuaDhPeVmL/2UDyH1qDL+KxBV/TndK9zCIiX0PzyKDTTSHxERDKO3GiOS2obh+/kLrMmkp" +
            "yBb13p5QlfsDujNIMiNROmt0NnvX2AV6oG5Xc2LO3VvsPmrmHo6rhH5vQH/w0FRw7ES1DZA+UFa0Rx2zQcU06Y0lEjHg0YexU9Xf" +
            "CSQbODeOT1h9AkN4j7qz+cLar1L4K+omul2lw0yEmScV5kUAjJ0oFZ7Xgtq530V6KD9sNrNKYq0l0mFz+ep6X7+GDJ68ymHB35N1" +
            "D4XsqG8jCafP6KGxafwjVcE46dEyN9UCfqTS8DI12hsD2AV1d6MzSObNTgXgcSUnbapTggY1IdrOHguO7y0U+YtXO4PcjpioMdio" +
            "21rEhlpSW+9htZ2eMzZkzYFtmEkHtkoxU9L4NYoKxlbFfdl7T9Rl9pca+fApded0vdkQb65hHtg7SEB6Xjf0agWVHWRTK1HtHfMg" +
            "fgEJird0s16kO3N7EJvQGvs+rpnrtX1MP+8CJF3qKmfnWd9eSnkam81+tskaiZoTTyL5kC+rffu8SkO7H5mRnsN0xNuUsRYScttL" +
            "98jdWLs+q+WChntK72NlrQRxWABsqz2Tm41+RO23f4lk0GTm5msVktDajCG4H+KTR1VNxarxBwFhje6qrJqy2n+lhwUFYb1EbVe1" +
            "HPHjCrzt9Trw39XWW1TgLUU0Sudc1diAUt++35wJKsxQnpHTcT87qgfnR+bgrKlnTTbEGwwbOqtgOamvB9XHdI2q1C1OrCcRoIS4" +
            "cUhrukmJybvq9Hwnoop9BCZxtlhQFRci2R4zyrY/r24VD4SmA25acd+JIxnBb3dEQdZUgvEwMsLCHri6k/7DBJ6XeqkSq9uQEVwr" +
            "5vtpheoNGmlJAfik2Z81XXfGcFdObyX8j4E/UEfzbxjH7ZLe1EwFUbDRkrv0bz8E/E+kRpYS2m+zi5t0F3Nfgwze3q8AvM2pG+id" +
            "AFTmsLZ+zro7EG+pI/kl/b3Dajt5Z3KN0S3fQHIeCR3+fX0Os+b6YwQxd4fsrJKOl80BTdfCzocNwI65sBljD96nF3i7EpOQ5ZH0" +
            "eXA2bnypSsE2RbnosYidZElG6myry5C5x19BMj/mzQO0BTWDJImmLpqx7A7h48D/UMJhVZVPtBhlUZbXMPPqVvoS3dNMq/r7WRv4" +
            "VSWYC448rskrPsrTF9RZW8X2f1Ob69PG5rI+QCocn6Fz/61qCM8hAfrDztXQcp7+OpIscLOC/w5lgNsiD9iOma1yrSQRm/CwkqS3" +
            "kUSCR3XDfBpW5uzcUYYabdQlV7fWpfROPy0zK1CAvqUH6X41KwaxuzcUgLkxsIPhfwT4Iz1BVyI5dP36EAbQJcYeuQRJfNiiQFww" +
            "zttYvfIeJHb7dbV75owZEABUpzf9qUqqdJw0a6pq+ivgb9VtdIru+G24vuawNm8Ap7PN29um7L7urr2sF2HNMOSXlEA9og50H5AY" +
            "Swlo58aigDyGBK/v14dwpfHA+zgjjlw0jbtnh0qyEK46qAQlSKe9Crx5dbN8RiWgNfhtk+2qnLcY0UDBdVz9lIeA/41khLzsyNCM" +
            "+cw269OcybpOgha4RTXPDuMKywYA4Iweph/rMw727lDuJVuHh7HiAHkc+K/qR/p9VYdBirQMSy5zVod1sUrCHfqz7+np3Ko2zi8r" +
            "g55X26/uSAp9JJ7N7QuJANZMeFslwg/V3fS2qipvj7bWSd1SQZzmle1/Fcl+qTknexn5wDipF937D+UgrQcAbRvfMDfuGfUp3aLS" +
            "6gK6K+5jIa+aA3RdVUoo0jmh0ucA8IsKwBq9SaI23b2fFAkS146dOqMk6HEklPYARfen8Psd4smp6yH5fO1JXQ/53WoD49xSMa0V" +
            "JOOykfCDdMwdSwCWncz3lCUuIKPhrzOnbYX4aPiY8XuJITVHkOyO2+mu1K+Zh94vW6XtNsFu7itI7PZNfT1Lb+uxIGE7rH8+o5VM" +
            "qT6LW1X6XeMOd1LiVgoeihW1Zx9SSX+Wom9NmwltJGC7LwWCcSWSVd0yKmuR7nTzslfHuEBOqno/aXyRsYlNVa8QkgoJBJZRt4Bv" +
            "UfTI26rSd5wGcTfoLhT6hJKHY84GjT2XUAIavv8B8O+QFLnZAVxnEyEBQx7crJKSZbWfHlBVfBMS/7VNsGsVXvpgLDcibhxfWlhm" +
            "69hKvNT56V4x6mcZieq86khGRncuYWcMDrmVZteq875jnmfWRwskCtoXjMM/HcUhyzbgAYUoiO0n96jahL8N/BOKuPFyhSpOKtgr" +
            "zp9XlVzZcaozrEW18e6jqFF5s4RkjFPTzcTZcg2nfcqm3geAhSLzUGSUjPLeNgqAwQ81q6fymL4uVvfKfoq62rIqO58n5+sq+tmP" +
            "NsZpk0SD5PypulYecv6uGr2ZNe0xAV0wW8JEo2voTuGP1VvbnzX00L8CPKb27QwjnHZf2+AHZ7N9MQyzoyC0PsQO/eea5H3URZvu" +
            "nEKbPLCgkvhBdek8jCQ+nCReXso6OJQHBZ/PSL4Fcbx/Tp+jb6uXOgDmzsvwHeBeVb+hyLw9Jvc7klU30mgW6S7wojl1yxSdp9by" +
            "6hgANg0gV5C0+N9XNh6K5a1BPxIbaEgAtGZKhrT9/TlFousy3X1s7KuprwDE15BE1czc+8yoLj4bkwcYTnCwDQ8i6d73qBthPuID" +
            "PFe1b1PKw+ce1Qd+GEmyfIwie8Uzy84YuyBsD5ctylwvNT7MvMTtYlPW3kec6Y8htb5eS2xaANpMknCz7wJ/qGD4txRx4zbV7SKq" +
            "PsM3Vj+NJEh8R1XtcX3lzu5cobvqKx8z4GEI3RakqOsiustE0wpbOPzsXSTN7X4kedY/u00LQGsIh9YeS8o4H1Jf1rwSlBl6u8cP" +
            "amuG3MD3lOW9hoTRvq9AtxIvYTRp8cMGn63zSFTyfQpJurAehJj5YPMAg/R8Ug/jktFKI3UtZWP2UH2k4rg6Ut9QF43t2NkaQBL6" +
            "DOnDqtqfVnJxSF+eSaaMv7HtB8rkSD32ryIht5By36C6IVLNmDXHKBrSrznZdBIBuGIkVkaR2PkGEve9ykmoKuB5N82CEo2/QPqu" +
            "JE5C5o4pMwEAtIz/QqQA7OMUCR3NiPvKS9DghThCd8LBujSHqo3pww11u6FIZ8EANEEyYGr0Tnz3BrZNj39AbZwfGbeOnc0xKd36" +
            "beivpmC7HskW/6oeUnsvvnrQtomrKfF4GHG6/y2SemXLaM/L2X7WMx++blMV/Adqw3Xo7l1oXQvLdMdxH9QN2k5vyA0ma8C2nbyU" +
            "ISHMf63S/Qy9vW06zg3ln9eDSPZQsLFtbXCyHpJmHJetspvTh3YKKeJ+k+6wUowk+P+HuOZJ3bgtxu3TYbKcq9Y2C40B9iOz3DLj" +
            "76uy/cL9nkWiHgcp2iTX6W3Ddt4B0DNkGy6qreJkhrbAPmQ1aeArez6zdJcUtPsQspaC7y2KmS0bZk+M87JqJPi5Zt0DHgSMW5Ca" +
            "ZDvHdmVCwWer6+aQ7KELjMmRRli8dUY3DON9HJnlltHdnm5djf1JeOC2SeSiume2GTsoLWGI1m6adVJj0pZNsA1z5+6haH0SNEWd" +
            "eIuNFkU+X6rS70E1a8IMuBXWeV7LpAAwNzbbIcRxvJ2ioWJZxkxYc0h0YF4N9WEN+FtvAFpCsQeJ2d5NEbfuN3skrBaSzf0IEo5s" +
            "091UPF/Pmxp3g9uqhaBCZhR8F9PbjT2JuB/OIqG3U8qgm86gnxQAYuzX/UhX+zD6K3w/I94zJ0R2jiOJHn+pLikf88034qYmSQ0v" +
            "qBTbhRQgbTEbY+1ay5TnEEdtC4lznjD3P7QKr3VkvyC+vy/oIbTAqTlTwz6702r33UcxSNq+/7o/h0kgIb5p9il1qbxCUfzukyUt" +
            "+HKKBkd+bNYkLDstM/T2O4AkaLTpHW4TIyyh+L6GVA4+iKRrpfROIpgCsMR2sde6oKq0FXFJWDvQOlwbSAXdXASo46567YHai/Ss" +
            "/rJqgVBAlZYA0AJrFvGFvk4RVcoYcdr9pJMQC5RzBYvvS50yWSuWEHAD0t3qWrpDZmXPx37vjJofK+NCvrIJ2wwor/fo1zgyYUR1" +
            "DSO+37BPgcmHpuKNCpeSj/eGOo+n1IOQMyaFVBmTtzrGlTBIyMhKhoT4/ItxlXzWt3c5RdP0Rh+pbjt4ocz320o+Xqc75ay1kSCc" +
            "RADaB+875icDSJOGs3nyMb6/jrHxwly9a+iu8U0HOKyHkYKrJx373/DygnSCAZhE7Lt+EZEG4j+cd0b6OJIR68fsKHu/SUmIHVQY" +
            "Gz4TXCpLSLrV8/p17CT/JAHQS6tTerJjtQ9lUZFZpF/KLqfixlEl2x4v25E8v8soUqbKukXYca+LSCOog4gzPi1xW01twHNwx4R/" +
            "v4E4U+tILPSCCOnwwJqj6B34Ht0jEsZJ6tnurjcgfaw/Ye6x7MB0nDZYRPoxPoE4oUNn1JVxueFsgsBn7ZUc6dFyn/5/B9IsCPN7" +
            "saZBoWrsI0hMecFt/kbbhAE4gRjMI8miv6WSO2SJlzXV9JI/TBV4zrheGCfbdxJVsB139RRSYHS6RFX7iMicujBuRupmx7XQPEjA" +
            "hpKOa5FQop1fXDVEekmZ77NIutVZ1rdP4aZWwTYrZBGJZzYrJEFipGJDAbig6js1JMTGWTfS7rNqeCv9Izf+YLZUuj+NzCY54d5/" +
            "SkKGICH8IJqYnQi9xTihWfc+NezzPjbVet9TkHCB9d6gpGOZ7qExZZPMQzesMPD6CYopBAnDH4RzXgMwNTZfGQDLSEwIzMcAvVH7" +
            "YAcVziB5fl/Vw9KiO23Kr7bTEEvKfl+nyPVLGcNI0CQ7otvma2dA4Ia1wnh1e/Kg2oW0Lf4VVcGZk4D97vGYquElqkfKTgE45M1L" +
            "BlSnK/QWr49DZ9NZZeo3IU2ZdkQkXJm0byPZzW+q6j1ZQsymABzyahl3ilfPZcZ7XW3BLcqgNyomaglVikRpbkaaiu9211+WahWc" +
            "0ktIr5t7EcfzAr1paWMtPSbNHRPWgto6x+jtiFD20Bu6wXuMUZ9vABmx7Lup6vYOpMHQFrorAmsV7Dc4mF9Auj/8lO6Gnp0pAIfr" +
            "qrAP8zgyxSeMyPJF6zEbcAapqbgR8QfGXDfr9fx9G41rEd/fFoohObFrSpxkS5Hw5GknYcc64XYzSMATCsBHkcmcMW+/N8RnkfDd" +
            "HcoyaxWqbj3uJVznJUid71bD1GOS2Uq+sN5F/KKNMbJrNy0AraQ6i3j7n1UJWPa7dlPqSGD/VgVgViIpR6l27efsVrfL59UssCAr" +
            "Gyhj0+lfQgbovEbhC0yYgM4P2QQDMKiXljK+w0jKeZmdZJtOZmrwX6ObX4uoxXzEz912MrgF+OeI4/liR0zSEvdTuOYzSEz8j5GU" +
            "qya9LUimAByh9A4Pe5HueGdeAt4AwJq6OfplmIxKCgYGnyIZOndTtA9ZprtLFRG3UWi0HsZJPGOeS70PCZsCcARrhd75bPkAQPDq" +
            "cD1AGKSbbU2c9WHiPtn0uLLeh5FCc/t3nUmTIpthDQoi+7NQa0sfyTnMawzSK9hxe5BMFz8ONS2x/YKEW0D8fn9j2D+Tono3owRM" +
            "Il/7haD8EOlRRgyCL88WU12NzDa+lWKUbdlMkg7dDcczJCfyeVXZYSRDkwnq+rWZANhC/GBLFJ2w+kVEakjS5xZDYEaVMZI4gtNA" +
            "HM6/h1S8bSXeXoMSOzCMODtrrjuZtE2bZBXsXQzL6oZ4ne65I94m8gC8BBlrMEtvI6RRgDAA8UJlvzciqVf1CtDZqZ9nkYbiTyG+" +
            "v3CfE9loszbBAPTgCsH8WWW3O+hOs7cREiuJFtSNc0q/tobsjrHpXpm+tqsL6BeRyEcSUbPWTLBF+a8ig77vVfV7NgLWKQDX0eaz" +
            "4xXCYL0rEAezzRlMS1w44d/HkUKnZfNshrGhtmNpSIrdr26XW5FQoLX5ahFCYWPBB4H/jPT2O2O+35lkKTKJy0q2UMjztrokjtKb" +
            "Ke07SIWf70IafB+gGMo3zCTVxAGwjRRFfVZtv7Zh4mkf26+DZDu/QfdMlUkZMbGpSEgekTDLFOWWeYla8pOWQqXcZXS3vBhmUoJV" +
            "/1tU8t2FOMETo/Z9Jk/iJNwRPWSdEmLCFIAbJ8lDiGqJYrRrPxITNn2LsuFkyNdku5POqboNdb4XRtirV702GnIEcTo/S9EncJKa" +
            "LW1aAHrQNOkeVDPo3+GAkAwJgEHyXQp8A/i0gtBKr1hb3Y6z0Z8B/hSp8T1lDt1Eul82mwT0IKpTdIQfxC4KcdVhOqQTp153qN13" +
            "tzEB2hTzS8ps3FzJxkEk5ewk3alYE8d8NyMAfRhuzthzg4DQSqJhuTR88kBd3S/WvdIpsWvDWkYGSb9CbwH+prGdNsPyfWMGqXpL" +
            "3HOYN3ZZUIFrcUrb/s0ziMO76Q5/LM3e5vq1kVzH7yH+v7Tk+qYAHCMAtpDcwNcNG46lpvvGlRci/sPtRn2vBnx2imcbCbHdjfT2" +
            "C3PvvG8vBsCaAvcw8Jh+zcy1TUzCQb+HtRnUrw2hhWGEc7r5O+g/SyRERI6rgb9gSExyDrZkYthp+P3rgH+BjFTYba4li5Ad214t" +
            "XO+DwF/ptQVishlm3G0aCehdEU0kRf0RJDbcciCNpeknSCbybcj8jdSQkkHrRGLZOGGkwt1If7/txNPG8ggpOqPq9wUFX4vJGKR9" +
            "XgLQOqU7iLM2tKZYirBKe+/BVtuBOIivozv2OutUchn47Bzf4Fv8sL7fhX3uwdtz7wPfB/4IKTJvRaTkplibhQXbMFsHCdAfQqIi" +
            "Zc2LfALAnNqA16o0PGakEQMy6dwQjYuRqrtrqB4mY/829Ig5jTQX+nMk48WGD9tTAI63RA+AO0MxBZIKECXudTXSl6WhqnzJvHdG" +
            "+VgEP0L2cmSa5XV0J5uWdTa1ZClDplkeNvtkzYKpCh5jMmI3NTYTOC9hrWFdAfxj4Dfpbo+RUkwhT420ivVrnldb8pNI5su8e59Y" +
            "oqxn8s2IhN90azNGQizJWFRWu63CpZI6O2xWpdYKEvZqqU12Rt8vr3iWW9X2uxa4Eykyn634G+sAD+n6JxCn8ynHqPPNCMDaJrqX" +
            "xKngUPBzpQIjc9KrTKoESTqPZCpfoeB7s4/626MS70uqwm9XOzCWCIshQPb7R4A/Q0apvqifa11M+RSA4w9CKwHnFEg7kEjELOWN" +
            "iGzeXkt/dx+Su3dSXSJnKLKaa0YN70TSq34J+IqSj4sMeMoKpFrO/nwa+A9I1sspelsMT1XwmK+OU6tvI32SdyNtz2wuYBkj7VDk" +
            "CtZUit2DOKcP05vhnCvAb1K1uz/i4klLzIQQLVlSkD+NhNxam9Xm28wAtHZSmCR0DOmadTXSbXTeACet0Aqerd6MdC9olgAjVNdt" +
            "d+8bK7G0nx+iGsf1Og9SlARsattvM5MQq1pb6lN7BpmTdqeCZIbuCEqsy6qVlPOOyVattgNYUvI7NvvmNDJQ5mmK8QwTn+t3PtqA" +
            "3hYM0mNJWW2YOjlnANqhug7X9/DrB/p+Sa05hW8xAPRlpLnQcxSFVQGoTAE4uSo52HmhljZFYrKXOOM/rWDVibP3yl6xv6u6plB1" +
            "t4hEPe6lSDgYy472UwCeG/isDdZWEtFGfILbkPhs6KO3otIwpjJtNVun5BWbzuT/PjiXM+MSelldLg8iNb4r9E53mgJwk6niJb3v" +
            "Peo+sey5LG8wSKys5FWjvKeLtw0zcyjuBb6ptt9ZuguNNj34NjMJKTtop3Wz55B64FmkWMjGi1sRKTZokVKsNVwA9QxFA6G3VPp9" +
            "V78GIpSxSTKdpxKw1+4Kku6sAjEY+5cikZLg8F1yqnPQ5uVWFVt1nTpisohkufwhveMU8vMJfOcLAD14guF/miJlfidFunvdqFSr" +
            "VpMBPyN1fx+q2s4o6J8HvqV232n93Bm627adN+t8UcE+7ttWVvy4SryngM8hmctV7TFWKsBXlrS6hJRTvqAgPKSfl0fcNvkUgJsX" +
            "gD5fr4NkTB9Gso8XkVZpO+ntqBXeI60AoGfg4fuvI8NjHkAyXUK6ve3z1zofwXc+AdCDpWYkWlMB8YgCcI9Rh/NILDi00S3rwxcA" +
            "fVQlXLAxE+AnKgFfdX8zQ3nO4nm1GefrffsKuW2Ikzp0yKorQbkZaafxMYrOq7F1FPiRvl6kGB12Eknl8iMkYs0zpxLwPFLJOIJx" +
            "Sm0zu7ZRdCFtIQmmdWdThmE5z6gU/SFF32ZP+GyE47wG3vkOQC+JYsVKuYLyOVWTzyNpV3Z2b/jdJjIm7DXg5wZ8MWKRTB/59GEM" +
            "6q6xB7Xf4L8QbmtH3iefPtopAPstnwdo53msRrPYxpI2ZjxdUwBWPothSK6YJJ2CbwrAVQNpkKE3sZSt6ZqSkKEz50F+PgXfgOv/" +
            "Aa4hOuQ25ddGAAAAAElFTkSuQmCC"
        guard let data = Data(base64Encoded: base64) else { return nil }
        return PlatformImage(data: data)
    }()

    // MARK: - Loading

    private func refreshComments() async {
        var succeeded = await loadComments()
        if lastLoadCancelled { return }
        if !succeeded {
            // fix246: one quiet retry — a transient
            // plugin/network blip on either segment
            // used to toast failure even when the
            // visible segment had refreshed fine.
            try? await Task.sleep(for: .milliseconds(600))
            if Task.isCancelled { return }
            succeeded = await loadComments()
            if lastLoadCancelled { return }
        }
        // Judge by the visible segment: the other
        // segment failing keeps its old entries and
        // must not report the refresh as failed.
        let visibleSucceeded = lastSegmentSucceeded[sort] ?? succeeded
        if succeeded || visibleSucceeded {
            FeedbackCenter.shared.show("已刷新", kind: .success)
        } else if segments.values.contains(where: { !$0.entries.isEmpty }) {
            FeedbackCenter.shared.show("评论刷新失败，已保留原评论", kind: .failure)
        } else {
            FeedbackCenter.shared.show("评论刷新失败", kind: .failure)
        }
    }

    /// 拉取评论（fix184 刷新修复）：同曲已有评论时按
    /// 刷新处理——不清空段数据、不卸载列表（列表卸载
    /// 会取消 refreshable 任务，取消路径曾把已清空的
    /// 段写回、刷新后变空态）；新数据整段拉成功才替
    /// 换，任一段失败保留该段旧评论与游标并返回
    /// false 由调用方提示。无已有评论（首进/换曲/错
    /// 误重试）走全量重置与全屏错误态。
    @discardableResult
    private func loadComments() async -> Bool {
        let preserving = loadedSourceKey == track.playbackKey
            && segments.values.contains { !$0.entries.isEmpty }
        if !preserving {
            isLoading = true
            error = nil
            segments = [.hot: SegmentState(), .latest: SegmentState()]
            metadataNotice = nil
            pluginUnavailable = false
            replyTarget = nil
            draft = ""
        }

        lastLoadCancelled = false
        do {
            let source = (track.source ?? track.sourceMetadata["source"] ?? "").lowercased()
            let sourceIsNetease = source.isEmpty || source == "wy" || source == "netease" || source == "163"
            let trackIsQQ = source == "tx" || source == "qq" || source == "qqmusic"
            let trackIsQishui = source == "qs" || source == "qishui"

            var resolvedTrack = track
            var routePlatform: LXCatalogPlatform = .wy
            if trackIsQishui {
                // Qishui comments read through the qishui
                // plugin (coda.comments@1 getComments).
                routePlatform = .qs
            } else if trackIsQQ {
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

            let segmentsSucceeded: Bool
            do {
                segmentsSucceeded = try await loadSegments(for: resolvedTrack, routePlatform: routePlatform)
            } catch {
                guard routePlatform == .tx else { throw error }
                resolvedTrack = try await matchedNeteaseTrack()
                routePlatform = .wy
                segmentsSucceeded = try await loadSegments(for: resolvedTrack, routePlatform: routePlatform)
            }

            commentTrack = resolvedTrack
            loadedSourceKey = track.playbackKey
            commentPlatform = routePlatform
            await alignPostingState()

            if (routePlatform == .wy && !sourceIsNetease)
                || (routePlatform == .tx && !trackIsQQ) {
                metadataNotice = routePlatform == .wy
                    ? "当前歌曲来自 \(LXCatalogPlatform.displayName(for: source))；评论和发表评论均使用网易云。"
                    : "当前歌曲来自 \(LXCatalogPlatform.displayName(for: source))；评论和发表评论均使用 QQ 音乐。"
            }
            isLoading = false
            return segmentsSucceeded
        } catch is CancellationError {
            isLoading = false
            lastLoadCancelled = true
            return false
        } catch {
            isLoading = false
            if preserving {
                // 刷新失败保留旧评论，不进全屏错误态。
                return false
            }
            pluginUnavailable = (error as? SongCommentsError) == .pluginUnavailable
                || (error as? LXCatalogError) == .platformUnavailable
            self.error = error.localizedDescription
            return false
        }
    }

    /// 两段首屏并发拉取：热门取 hotComments、最新取
    /// comments；后续分页按段续拉（loadMore）。返回
    /// 两段是否都成功；两段皆失败且无任何旧评论可保
    /// 留时抛 loadFailed 进全屏错误态（QQ 路线借此
    /// 回退网易云匹配），有旧评论时返回 false 保留。
    private func loadSegments(for commentTrack: Track,
                              routePlatform: LXCatalogPlatform) async throws -> Bool {
        async let hotLoad = loadSegmentPage(.hot, track: commentTrack, routePlatform: routePlatform, reset: true)
        async let latestLoad = loadSegmentPage(.latest, track: commentTrack, routePlatform: routePlatform, reset: true)
        let (hotSucceeded, latestSucceeded) = await (hotLoad, latestLoad)
        lastSegmentSucceeded = [.hot: hotSucceeded, .latest: latestSucceeded]
        if !hotSucceeded, !latestSucceeded,
           !segments.values.contains(where: { !$0.entries.isEmpty }) {
            throw SongCommentsError.loadFailed
        }
        return hotSucceeded && latestSucceeded
    }

    private func loadMore() async {
        guard let commentTrack, visible.hasMore, !visible.loadingMore else { return }
        await loadSegmentPage(sort, track: commentTrack, routePlatform: commentPlatform, reset: false)
    }

    /// 一页续拉：网易云最新段带 beforeTime 游标（末条
    /// 时间毫秒）稳定分页，热门段与 QQ 两段按 offset
    /// 分页；全程按评论 id 去重。返回本页是否成功。
    /// fix184：重置拉取期间保留旧段上屏（不写空段卸
    /// 载列表）；成功才整段替换（新游标与新段对齐：
    /// offset=本页条数、before=本页末条时间）；失败
    /// 或取消时原样保留旧段（条目、游标、hasMore 不
    /// 动），无旧条目时才落失败态。
    @MainActor
    @discardableResult
    private func loadSegmentPage(
        _ segment: Sort, track: Track,
        routePlatform: LXCatalogPlatform, reset: Bool
    ) async -> Bool {
        let existing = segments[segment] ?? SegmentState()
        var state = reset ? SegmentState() : existing
        guard !state.loadingMore else { return false }
        if !reset, !state.hasMore { return false }
        // Generation guard (fix184 review L4): a reset
        // bumps the generation; write-backs from an
        // older in-flight load are dropped instead of
        // overwriting the refreshed segment.
        let generation = reset ? existing.loadGeneration + 1 : existing.loadGeneration
        state.loadGeneration = generation
        state.loadingMore = true
        if reset, !existing.entries.isEmpty {
            // 刷新中保留旧条目上屏，只亮续拉标志。
            var visibleState = existing
            visibleState.loadingMore = true
            visibleState.loadGeneration = generation
            segments[segment] = visibleState
        } else {
            segments[segment] = state
        }
        let ownUserID = routePlatform == .wy
            ? (PluginManager.shared.platform(for: .netease)?.activeUserID ?? "")
            : (routePlatform == .qs
                ? (PluginManager.shared.platform(for: .qishui)?.activeUserID ?? "")
                : (PluginManager.shared.platform(for: .qq)?.activeUserID ?? ""))
        do {
            let page = try await LXCatalogService.comments(
                track: track, sort: segment.pluginSort,
                offset: state.nextOffset, limit: 25,
                before: state.beforeCursor)
            guard !Task.isCancelled else {
                restoreSegment(segment, generation: generation)
                return false
            }
            guard segments[segment]?.loadGeneration == generation else {
                // A newer load owns this segment now.
                return false
            }
            let raw = segment == .hot ? page.hotComments : page.comments
            var seen = Set(state.entries.map(\.id))
            let fresh = raw.map { DisplayComment($0, ownUserID: ownUserID) }
                .filter { seen.insert($0.id).inserted }
            state.entries += fresh
            state.total = page.total
            // Advance by the server row count when the
            // source reports one (QQ host read drops
            // some rows locally; fix184 S10).
            state.nextOffset += page.rawCount > 0 ? page.rawCount : raw.count
            if let last = raw.last, last.time.timeIntervalSince1970 > 0 {
                state.beforeCursor = last.time.timeIntervalSince1970 * 1_000
            }
            state.hasMore = page.hasMore && !raw.isEmpty
            state.failed = false
            state.loadingMore = false
            state.settled = true
            segments[segment] = state
            return true
        } catch is CancellationError {
            restoreSegment(segment, generation: generation)
            return false
        } catch {
            guard segments[segment]?.loadGeneration == generation else {
                return false
            }
            if existing.entries.isEmpty {
                state.failed = true
                state.hasMore = false
                state.loadingMore = false
                state.settled = true
                segments[segment] = state
            } else {
                restoreSegment(segment, generation: generation)
            }
            return false
        }
    }

    /// 失败/取消回滚：只清当前段值的续拉标志，条目
    /// 与分页游标不动；不整段替换快照，以免吞掉
    /// await 期间的点赞/删除乐观更新（fix184 复核
    /// L4）。generation 不一致说明新加载已接管，
    /// 本次回滚直接放弃。
    @MainActor
    private func restoreSegment(_ segment: Sort, generation: Int) {
        guard segments[segment]?.loadGeneration == generation else { return }
        segments[segment]?.loadingMore = false
    }

    /// 发表状态对齐（fix173）：先等账号桥把插件会话
    /// 恢复到位再判定，宿主账号态与插件会话态不再
    /// 脱节；无写能力 → 只读（明确呈现），有写能力
    /// 且会话在场 → 可发，会话不在场 → 登录引导。
    @MainActor
    private func alignPostingState() async {
        let provider: MusicProvider = commentPlatform == .wy ? .netease : (commentPlatform == .qs ? .qishui : .qq)
        _ = await PluginAccountBridge.shared.restoreDerivedSession(for: provider)
        if commentPlatform == .tx {
            // QQ 写走宿主官方通道（fix184）：门控看宿主
            // QQ 会话，不看 QQ 插件的评论写能力位。
            if await QQDurationReporter.shared.hasQQCommentSession() {
                canLikeComments = true
                canDeleteComments = true
                postingState = .available
            } else {
                canLikeComments = false
                canDeleteComments = false
                postingState = .loginRequired
            }
            return
        }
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
        // QQ 正文上限按 H5 通道有据的 300 字封顶
        // （musicu 上限未实证，fix184 研究）。
        if commentPlatform == .tx, content.count > 300 {
            FeedbackCenter.shared.show("QQ 评论最多 300 字", kind: .failure)
            return
        }
        isPosting = true
        defer { isPosting = false }
        do {
            let addedID = try await LXCatalogService.postComment(
                track: commentTrack, content: content,
                replyingTo: replyTarget?.id,
                replyRootID: replyTarget?.rootID)
            draft = ""
            replyTarget = nil
            await loadComments()
            // 发表后可见性核对（fix184 S2）：服务端已
            // 收但最新段暂未见新 CmId（异步审核窗口）
            // 时明示稍后刷新可见，避免用户重发重复。
            if let addedID, !addedID.isEmpty,
               !segments.values.contains(where: { segment in
                   segment.entries.contains { entry in
                       entry.id == addedID
                           || entry.replies.contains { $0.id == addedID }
                   }
               }) {
                FeedbackCenter.shared.show(
                    "评论已发送，稍后下拉刷新可见", kind: .success)
            } else {
                FeedbackCenter.shared.show("评论已发送", kind: .success)
            }
        } catch is CancellationError {
            return
        } catch let writeError as QQDurationReporter.QQCommentWriteError {
            if case .verifyRequired(let url, _) = writeError {
                // 10009 风控：评论已被服务端记录但需验证
                // 后才展示。清草稿防重复发送，打开验证页，
                // 回来刷新核对（不自动重发）。
                draft = ""
                replyTarget = nil
                await loadComments()
                FeedbackCenter.shared.show(
                    "评论需要完成安全验证，验证后下拉刷新确认", kind: .failure)
                if let verifyURL = URL(string: url), !url.isEmpty {
                    openURL(verifyURL)
                }
            } else {
                FeedbackCenter.shared.show(
                    "发表失败：\(writeError.localizedDescription)", kind: .failure)
            }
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
        } catch is CancellationError {
            applyLike(commentID: comment.id, liked: !target, delta: target ? -1 : 1)
            return
        } catch {
            // 乐观更新失败回滚（保留）；网易云风控拦截
            // 如实说明官方拦截并给解风控处置，不假装
            // 成功（fix184）。
            applyLike(commentID: comment.id, liked: !target, delta: target ? -1 : 1)
            if let likeError = error as? NeteaseCommentLikeError,
               case .deviceRisk = likeError {
                FeedbackCenter.shared.show(
                    "网易云风控拦截了这次点赞（\(likeError.localizedDescription)），已撤销。先在官方网易云 App 里点赞一次或完成安全验证，再回来试",
                    kind: .failure)
            } else if (error as? PluginPlatformError) == .authRequired {
                FeedbackCenter.shared.show(
                    "登录已过期，请重新登录后点赞", kind: .failure)
            } else {
                FeedbackCenter.shared.show(
                    "操作失败：\(error.localizedDescription)", kind: .failure)
            }
        }
    }

    private func applyLike(commentID: String, liked: Bool, delta: Int) {
        for key in segments.keys {
            segments[key]?.entries = (segments[key]?.entries ?? []).map { item in
                var item = item
                if item.id == commentID {
                    item.liked = liked
                    item.likedCount = max(0, item.likedCount + delta)
                }
                item.replies = item.replies.map { reply in
                    guard reply.id == commentID else { return reply }
                    var reply = reply
                    reply.liked = liked
                    reply.likedCount = max(0, reply.likedCount + delta)
                    return reply
                }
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
                    let wasPresent = segment.entries.contains { $0.id == comment.id }
                    segment.entries.removeAll { $0.id == comment.id }
                    segment.entries = segment.entries.map { item in
                        var item = item
                        item.replies.removeAll { $0.id == comment.id }
                        return item
                    }
                    // Keep the header total honest until
                    // the next refresh (fix184 S4).
                    if wasPresent {
                        segment.total = max(0, segment.total - 1)
                    }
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
    // var：点赞/删除楼中楼时就地更新子评论（fix184）。
    var replies: [DisplayComment]
    /// Floor owner's id for replies (QQ rootCmID,
    /// fix184 review L5); empty for floor owners.
    let rootID: String

    init(_ comment: PluginComment, ownUserID: String) {
        id = comment.id
        content = comment.content
        author = comment.user.nickname.isEmpty ? nil : comment.user.nickname
        avatarURL = comment.user.avatarURL
        location = comment.location
        likedCount = comment.likedCount
        liked = comment.liked
        isOwn = comment.isOwn
            || (!ownUserID.isEmpty && comment.user.id == ownUserID)
        date = comment.time.timeIntervalSince1970 > 0 ? comment.time : nil
        if let nickname = comment.replyToNickname, let content = comment.replyToContent {
            replyTo = ReplyTo(nickname: nickname, content: content)
        } else {
            replyTo = nil
        }
        replies = comment.replies.map { DisplayComment($0, ownUserID: ownUserID) }
        rootID = comment.rootID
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

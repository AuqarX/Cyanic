// CarPlayConnector.swift — CarPlay lifecycle + template assembly + tap bridging.
// The single public type in KumoneCore, forwarded to by the app target's CarPlaySceneDelegate.

#if os(iOS)
import CarPlay
import Observation
import UIKit

/// Owns the CarPlay connection lifecycle, the template hierarchy, and data loading.
/// It's a singleton — activated when a CarPlay scene connects, cleaned up when it disconnects.
@MainActor
public final class CarPlayConnector: NSObject {

    public static let shared = CarPlayConnector()

    // MARK: - State

    private weak var interfaceController: CPInterfaceController?
    private var tabBar: CPTabBarTemplate?
    private var recommendTab: CPListTemplate?
    private var curatedTab: CPListTemplate?
    private var fmTab: CPListTemplate?
    private var libraryTab: CPListTemplate?

    private var content = CarPlayContentStore()
    private var playerObservationGeneration = 0
    private var lastObservedTrackID: Track.ID?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0

    // MARK: - Now Playing buttons
    // like / dislike are created once in didConnect and cached, because their visual state is
    // driven by mutable properties (isSelected / isEnabled). shuffle and repeat instead carry
    // their state in the button *image*, and CPNowPlayingImageButton's image is immutable, so
    // those two are rebuilt from scratch on every refresh.
    private var likeButton: CPNowPlayingAddToLibraryButton?
    private var dislikeButton: CPNowPlayingImageButton?

    override init() {
        super.init()
    }

    // MARK: - Lifecycle

    /// Called when the CarPlay scene connects. Builds the root template and kicks off data loading.
    public func didConnect(interfaceController: CPInterfaceController, window: CPWindow) {
        self.interfaceController = interfaceController

        // Force PlayerService to initialize (sets up the audio session and remote commands).
        _ = PlayerService.shared

        // PlayerService 状态观察（#139 @Observable 迁移）：
        // 旧 Combine $publisher sink 改 withObservationTracking
        // 递归重挂；dropFirst/removeDuplicates 语义由
        // 「只在变化时触发 + 曲目 id 守卫」等价实现。
        // generation 在连接/断开时递增，过期重挂自动停。
        playerObservationGeneration += 1
        observePlayerState(generation: playerObservationGeneration)
        observeAccountState(generation: playerObservationGeneration)
        observeFavorites(generation: playerObservationGeneration)

        // Configure the Now Playing buttons (persistent — live for the singleton's lifetime).
        configureNowPlayingButtons()

        // Build and install the root template.
        let root = makeRootTemplate()
        tabBar = root
        interfaceController.setRootTemplate(root, animated: true, completion: nil)

        // On cold start, finish account bootstrap first, then load all four tabs in their final logged-in/out state.
        scheduleFullReload(bootstrapIfNeeded: true)
    }

    /// Called when the CarPlay scene disconnects. Clears template references but doesn't stop playback.
    public func didDisconnect() {
        CPNowPlayingTemplate.shared.remove(self)
        playerObservationGeneration += 1
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        interfaceController = nil
        tabBar = nil
        recommendTab = nil
        curatedTab = nil
        fmTab = nil
        libraryTab = nil
    }

    // MARK: - Root template

    /// Builds the CPTabBarTemplate (Recommend / Curated / Roaming / Library) — mirrors the App's IOSTab layout 1:1.
    private func makeRootTemplate() -> CPTabBarTemplate {
        let recommend = CPListTemplate(title: "推荐", sections: [])
        recommend.tabImage = UIImage(systemName: "house")
        recommend.emptyViewTitleVariants = ["正在加载推荐…"]

        let curated = CPListTemplate(title: "精选", sections: [])
        curated.tabImage = UIImage(systemName: "square.grid.2x2")
        curated.emptyViewTitleVariants = ["正在加载精选…"]

        let fm = CPListTemplate(title: "漫游", sections: [])
        fm.tabImage = UIImage(systemName: "dot.radiowaves.left.and.right")
        fm.emptyViewTitleVariants = [String(localized: "请先登录网易云音乐")]

        let library = CPListTemplate(title: "我的", sections: [])
        library.tabImage = UIImage(systemName: "person.crop.circle")
        library.emptyViewTitleVariants = [String(localized: "请先登录网易云音乐")]

        self.recommendTab = recommend
        self.curatedTab = curated
        self.fmTab = fm
        self.libraryTab = library

        // CPNowPlayingTemplate is auto-presented by CarPlay whenever audio plays; it can't be added as a CPTabBarTemplate tab.
        return CPTabBarTemplate(templates: [recommend, curated, fm, library])
    }

    // MARK: - Now Playing button configuration

    /// Creates and caches the like / dislike buttons in didConnect, wires up the queue and
    /// album-artist controls, then installs the button row on CPNowPlayingTemplate.
    /// - like (CPNowPlayingAddToLibraryButton): always shown, mirrors the App's global LikeButton.
    /// - dislike (CPNowPlayingImageButton): only shown while in FM mode, mirroring the trash button in the App's FMView.
    /// - shuffle / repeat: only shown outside FM mode, where the queue is fixed and reorderable.
    ///   FM has no queue to shuffle or loop, so showing them there would be dead controls.
    /// PlayerService @Observable 状态观察（#139）：四组
    /// 追踪与旧 Combine sink 一一对应，各组只重挂
    /// 自己（整组重挂会指数复制注册）——FM 模式翻转
    /// 刷按钮+FM 页、随机/循环刷按钮、播放状态刷
    /// FM 页、切歌同步喜欢按钮选中态（id 守卫等价
    /// 旧 removeDuplicates(by: id)）。
    /// AccountStore @Observable 状态观察（#139 批 2）：
    /// 旧 $profile/$userPlaylists 的 dropFirst+
    /// removeDuplicates 由「连接时记基线 + 变化时
    /// 全等守卫」等价实现——登录/登出整表重建、
    /// 歌单变化只刷资料库页（登出清空同样触发）。
    private func observeAccountState(generation: Int) {
        lastObservedProfile = AccountStore.shared.profile
        lastObservedUserPlaylists = AccountStore.shared.userPlaylists
        observeProfile(generation: generation)
        observeUserPlaylists(generation: generation)
    }

    private var lastObservedProfile: UserProfile?
    private var lastObservedUserPlaylists: [PlaylistSummary] = []

    private func observeProfile(generation: Int) {
        withObservationTracking {
            _ = AccountStore.shared.profile
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerObservationGeneration == generation
                else { return }
                let profile = AccountStore.shared.profile
                if profile != self.lastObservedProfile {
                    self.lastObservedProfile = profile
                    self.rebuildAllTabs()
                }
                self.observeProfile(generation: generation)
            }
        }
    }

    private func observeUserPlaylists(generation: Int) {
        withObservationTracking {
            _ = AccountStore.shared.userPlaylists
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerObservationGeneration == generation
                else { return }
                let playlists = AccountStore.shared.userPlaylists
                if playlists != self.lastObservedUserPlaylists {
                    self.lastObservedUserPlaylists = playlists
                    self.refreshLibraryTab()
                }
                self.observeUserPlaylists(generation: generation)
            }
        }
    }

    /// Local favorites changes (the player is source-agnostic)
    /// keep the CarPlay Now Playing button in sync.
    private func observeFavorites(generation: Int) {
        withObservationTracking {
            _ = FavoritesStore.shared.tracks
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerObservationGeneration == generation
                else { return }
                if let track = PlayerService.shared.currentTrack {
                    self.likeButton?.isSelected = FavoritesStore.shared.contains(track)
                }
                self.observeFavorites(generation: generation)
            }
        }
    }

    private func observePlayerState(generation: Int) {
        observeFMMode(generation: generation)
        observeShuffleRepeat(generation: generation)
        observePlaying(generation: generation)
        observeCurrentTrack(generation: generation)
    }

    private func observeFMMode(generation: Int) {
        withObservationTracking {
            _ = PlayerService.shared.isFMMode
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerObservationGeneration == generation
                else { return }
                self.refreshNowPlayingButtons()
                self.updateFMTab()
                self.observeFMMode(generation: generation)
            }
        }
    }

    private func observeShuffleRepeat(generation: Int) {
        withObservationTracking {
            _ = PlayerService.shared.shuffleEnabled
            _ = PlayerService.shared.repeatMode
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerObservationGeneration == generation
                else { return }
                self.refreshNowPlayingButtons()
                self.observeShuffleRepeat(generation: generation)
            }
        }
    }

    private func observePlaying(generation: Int) {
        withObservationTracking {
            _ = PlayerService.shared.isPlaying
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerObservationGeneration == generation
                else { return }
                self.updateFMTab()
                self.observePlaying(generation: generation)
            }
        }
    }

    private func observeCurrentTrack(generation: Int) {
        withObservationTracking {
            _ = PlayerService.shared.currentTrack
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playerObservationGeneration == generation
                else { return }
                let track = PlayerService.shared.currentTrack
                if track?.id != self.lastObservedTrackID {
                    self.lastObservedTrackID = track?.id
                    self.likeButton?.isSelected =
                        track.map { FavoritesStore.shared.contains($0) } ?? false
                }
                self.observeCurrentTrack(generation: generation)
            }
        }
    }

    private func configureNowPlayingButtons() {
        let nowPlaying = CPNowPlayingTemplate.shared

        // Up Next: CarPlay leaves this button dead unless the app both enables it and pushes its
        // own template from the observer callback below.
        nowPlaying.isUpNextButtonEnabled = true
        nowPlaying.upNextTitle = "播放队列"
        nowPlaying.isAlbumArtistButtonEnabled = true
        nowPlaying.add(self)

        // "Like" button — uses the system's "add to library" styled button.
        let like = CPNowPlayingAddToLibraryButton(handler: { _ in
            guard let track = PlayerService.shared.currentTrack else { return }
            let isLiked = FavoritesStore.shared.toggle(track)
            FeedbackCenter.shared.show(isLiked ? "已收藏" : "已取消收藏", kind: .success)
        })
        like.isEnabled = true
        like.isSelected = PlayerService.shared.currentTrack
            .map { FavoritesStore.shared.contains($0) } ?? false
        self.likeButton = like

        // "Dislike" button — custom SF Symbol icon, only shown and enabled while FM mode is on.
        let dislike = CPNowPlayingImageButton(
            image: UIImage(systemName: "hand.thumbsdown.fill")!,
            handler: { _ in PlayerService.shared.fmTrash() }
        )
        dislike.isEnabled = PlayerService.shared.isFMMode
        self.dislikeButton = dislike

        refreshNowPlayingButtons()
    }

    /// Recomputes the whole Now Playing button row from current player state.
    private func refreshNowPlayingButtons() {
        guard let likeButton, let dislikeButton else { return }
        let player = PlayerService.shared
        let isFMMode = player.isFMMode

        dislikeButton.isEnabled = isFMMode

        var buttons: [CPNowPlayingButton] = [likeButton]
        if isFMMode {
            buttons.append(dislikeButton)
        } else {
            buttons.append(makeShuffleButton(enabled: player.shuffleEnabled))
            buttons.append(makeRepeatButton(mode: player.repeatMode))
        }

        CPNowPlayingTemplate.shared.updateNowPlayingButtons(buttons)
    }

    /// A tinted `shuffle` glyph — red when shuffle is on, muted when off.
    /// The tint has to be baked into the image (`.alwaysOriginal`) because
    /// CPNowPlayingImageButton exposes no selected/tint state of its own.
    private func makeShuffleButton(enabled: Bool) -> CPNowPlayingImageButton {
        let image = nowPlayingGlyph("shuffle", active: enabled)
        return CPNowPlayingImageButton(image: image) { _ in
            PlayerService.shared.toggleShuffle()
        }
    }

    /// A tinted `repeat` / `repeat.1` glyph tracking the three-state repeat mode.
    private func makeRepeatButton(mode: RepeatMode) -> CPNowPlayingImageButton {
        let symbol = mode == .one ? "repeat.1" : "repeat"
        let image = nowPlayingGlyph(symbol, active: mode != .off)
        return CPNowPlayingImageButton(image: image) { _ in
            PlayerService.shared.cycleRepeatMode()
        }
    }

    private func nowPlayingGlyph(_ systemName: String, active: Bool) -> UIImage {
        let config = UIImage.SymbolConfiguration(pointSize: 18, weight: active ? .bold : .regular)
        let tint: UIColor = active ? .systemRed : .secondaryLabel
        return UIImage(systemName: systemName, withConfiguration: config)?
            .withTintColor(tint, renderingMode: .alwaysOriginal)
            ?? UIImage()
    }

    // MARK: - Now Playing navigation

    /// Pushes the live playback queue when the driver taps the Up Next button.
    private func showQueue() {
        let player = PlayerService.shared
        let template = CarPlayTemplateFactory.queueTemplate(
            current: player.currentTrack,
            upcoming: player.upcomingTracks,
            onCurrentTap: { [weak self] in
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
            },
            onTrackTap: { [weak self] track in
                PlayerService.shared.jumpTo(track)
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
            }
        )
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    /// Stage 4: every CarPlay catalogue read is plugin-supplied
    /// through the funnel. Without an enabled NetEase plugin the
    /// sections are empty and the empty-state wording names the
    /// plugin instead of a generic "no content".
    private var neteasePluginAbsent: Bool {
        PluginManager.shared.platform(for: .netease) == nil
    }

    private var pluginAbsentEmptyTitles: [String] {
        [String(localized: "网易云插件未启用")]
    }

    /// Opens the current track's album, falling back to its first artist when the track carries no
    /// album (cloud-disk uploads and some FM tracks decode with `album.id == 0`).
    private func showAlbumOrArtistOfCurrentTrack() {
        guard let track = PlayerService.shared.currentTrack else { return }

        if track.album.id > 0 {
            pushTracks(
                title: track.album.name,
                load: {
                    try? await LXCatalogService.albumTracks(
                        source: .wy, albumID: String(track.album.id),
                        name: track.album.name,
                        artistName: track.artists.first?.name ?? "")
                },
                context: .album(id: track.album.id, name: track.album.name),
                source: .album(track.album.id)
            )
        } else if let artist = track.artists.first, artist.id > 0 {
            pushTracks(
                title: artist.name,
                load: { try? await LXCatalogService.artistTracks(source: .wy, id: String(artist.id)) },
                context: .artist(id: artist.id, name: artist.name),
                source: .artist(artist.id)
            )
        }
    }

    // MARK: - Data loading

    /// The Recommend tab's section order matches `HomeView.loadedBody` 1:1.
    private static let homeToplistWhitelist: Set<Int> = [
        19_723_756, 3_779_629, 2_884_035, 3_778_678, 60_198
    ]

    /// Loads all four tabs' data into an independent snapshot in parallel.
    /// The last three fetchers are guarded by `loggedIn` so logged-out callers don't hit a guaranteed 401.
    private func loadAllTabs(into content: CarPlayContentStore, loggedIn: Bool) async {
        async let r: Void = content.fetchRecommendPlaylists(loggedIn: loggedIn)
        async let c: Void = content.fetchCuratedPlaylists()
        async let o: Void = content.fetchOfficialPlaylists()
        async let ch: Void = content.fetchChinesePlaylists()
        async let t: Void = content.fetchToplists()
        async let d: Void = content.fetchDailyTracks(loggedIn: loggedIn)
        async let e: Void = content.fetchRecentsTracks(loggedIn: loggedIn)
        async let l: Void = content.fetchCloudTracks(loggedIn: loggedIn)
        async let rd: Void = content.fetchRadarPlaylists(loggedIn: loggedIn)
        async let al: Void = content.fetchNewAlbums()
        async let ar: Void = content.fetchTopArtists()

        _ = await (r, c, o, ch, t, d, e, l, rd, al, ar)
    }

    /// Only the latest batch of requests is allowed to commit, so cold-start or account-switch races can't let an older account's data clobber a newer one.
    private func scheduleFullReload(bootstrapIfNeeded: Bool) {
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if bootstrapIfNeeded, !AccountStore.shared.isBootstrapped {
                await AccountStore.shared.bootstrap()
            }
            guard !Task.isCancelled,
                  generation == loadGeneration,
                  interfaceController != nil else { return }

            let nextContent = CarPlayContentStore()
            let loggedIn = AccountStore.shared.isLoggedIn
            await loadAllTabs(into: nextContent, loggedIn: loggedIn)
            guard !Task.isCancelled,
                  generation == loadGeneration,
                  interfaceController != nil else { return }

            content = nextContent
            updateRecommendTab()
            updateCuratedTab()
            updateFMTab()
            updateLibraryTab()
        }
    }

    /// Refreshes the Recommend tab's sections, matching `App HomeView.loadedBody` exactly:
    /// 1. Today's picks (feature cards: Daily / Personal FM / Heartbeat) — login-only
    /// 2. Recommended playlists
    /// 3. Radar playlists — login-only
    /// 4. Toplists (5 fixed IDs, same as the App)
    /// 5. New albums
    /// 6. Recommended artists
    private func updateRecommendTab() {
        guard let recommendTab else { return }
        var sections: [CPListSection] = []
        let loggedIn = AccountStore.shared.isLoggedIn

        // 1. Today's picks — feature cards
        if loggedIn {
            sections.append(contentsOf: CarPlayTemplateFactory.recommendFeatureSections(
                onTap: { [weak self] feature in self?.handleRecommendFeatureTap(feature) }
            ))
        }

        // 2. Recommended playlists (skipped when empty so a
        // plugin-absent load reaches the tab's empty state
        // instead of rendering a blank section)
        if !content.recommendPlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.playlistSections(
                content.recommendPlaylists,
                onPlaylistTap: { [weak self] playlist in
                    self?.pushPlaylistDetail(playlist)
                }
            ))
        }

        // 3. Radar playlists — login-only
        if loggedIn, !content.radarPlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.radarPlaylistSections(
                content.radarPlaylists,
                onTap: { [weak self] radar in self?.pushRadarPlaylist(radar) }
            ))
        }

        // 4. Toplists (5 entries, filtered with the same whitelist App HomeView uses).
        let homeToplists = content.toplists.filter {
            Self.homeToplistWhitelist.contains($0.id)
        }
        if !homeToplists.isEmpty {
            let toplistItems = homeToplists.map { toplist -> CPListItem in
                let item = CPListItem(text: toplist.name, detailText: toplist.updateFrequency)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushToplistDetail(toplist)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: toplist.coverImgUrl)
                return item
            }
            sections.append(CPListSection(items: toplistItems, header: "排行榜", sectionIndexTitle: nil))
        }

        // 5. New albums
        if !content.newAlbums.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.newAlbumSections(
                content.newAlbums,
                onTap: { [weak self] album in self?.pushAlbum(album) }
            ))
        }

        // 6. Recommended artists
        if !content.topArtists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.topArtistSections(
                content.topArtists,
                onTap: { [weak self] artist in self?.pushArtist(artist) }
            ))
        }

        recommendTab.updateSections(sections)
        if sections.isEmpty {
            recommendTab.emptyViewTitleVariants = neteasePluginAbsent
                ? pluginAbsentEmptyTitles
                : ["暂无推荐歌单"]
        }
    }

    /// Tap handler for the Recommend tab's top feature rows:
    /// - Daily → push the tracks list (reuses the Library tab's .daily entry)
    /// - Personal FM → start FM
    /// - Heartbeat → use `likedSongsPlaylist` + `likedTrackIDs` to drive `intelligenceList` (same as HomeView)
    private func handleRecommendFeatureTap(_ feature: CarPlayRecommendFeature) {
        switch feature {
        case .daily:
            pushLibraryEntry(.daily, liked: nil)
        case .fm:
            PlayerService.shared.startFM()
        case .heartbeat:
            startHeartbeatMode()
        }
    }

    /// Heartbeat mode: pick one random liked track as a seed, then ask
    /// `intelligenceList` for a similar queue. Copied from `HomeView.startHeartbeatMode`
    /// so we don't have to expose HomeView to CarPlay.
    private func startHeartbeatMode() {
        let account = AccountStore.shared
        guard let likedList = account.likedSongsPlaylist else {
            FeedbackCenter.shared.show(String(localized: "未找到我喜欢的音乐"), kind: .failure)
            return
        }
        Task {
            guard let seed = account.likedTrackIDs.randomElement() else {
                FeedbackCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧"), kind: .info)
                return
            }
            do {
                let tracks = try await LXCatalogService.intelligenceList(platform: .wy, songID: seed, playlistID: likedList.id)
                guard !tracks.isEmpty else {
                    FeedbackCenter.shared.show(String(localized: "心动模式暂时不可用"), kind: .failure)
                    return
                }
                PlayerService.shared.play(
                    tracks: tracks,
                    source: .playlist(likedList.id),
                    context: .heartbeat
                )
                FeedbackCenter.shared.show(String(localized: "已开启心动模式"), kind: .success)
            } catch {
                FeedbackCenter.shared.show(error.localizedDescription, kind: .failure)
            }
        }
    }

    /// Refreshes the Curated tab's sections: high-quality + hot + toplists + official + Chinese playlists.
    /// Mirrors the category chips in App ExploreView (All / Featured / Toplists / Official / Chinese).
    private func updateCuratedTab() {
        guard let curatedTab else { return }
        var sections: [CPListSection] = []
        if !content.highQualityPlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.playlistSections(
                content.highQualityPlaylists,
                onPlaylistTap: { [weak self] playlist in
                    self?.pushPlaylistDetail(playlist)
                }
            ))
        }
        if !content.hotPlaylists.isEmpty {
            let hotItems = content.hotPlaylists.map { playlist -> CPListItem in
                let item = CPListItem(text: playlist.name, detailText: nil)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushPlaylistDetail(playlist)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: playlist.coverURL)
                return item
            }
            sections.append(CPListSection(items: hotItems, header: "热门歌单", sectionIndexTitle: nil))
        }
        // Toplists get their own section below.
        if !content.toplists.isEmpty {
            let toplistItems = content.toplists.map { toplist -> CPListItem in
                let item = CPListItem(text: toplist.name, detailText: toplist.updateFrequency)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushToplistDetail(toplist)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: toplist.coverImgUrl)
                return item
            }
            sections.append(CPListSection(items: toplistItems, header: "排行榜", sectionIndexTitle: nil))
        }
        // Official playlists — backs the "Official" chip in App ExploreView.
        if !content.officialPlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.playlistSections(
                content.officialPlaylists,
                onPlaylistTap: { [weak self] playlist in self?.pushPlaylistDetail(playlist) },
                header: "官方歌单"
            ))
        }
        // Chinese playlists — backs the "Chinese" chip in App ExploreView.
        if !content.chinesePlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.playlistSections(
                content.chinesePlaylists,
                onPlaylistTap: { [weak self] playlist in self?.pushPlaylistDetail(playlist) },
                header: "华语歌单"
            ))
        }
        curatedTab.updateSections(sections)
        if content.highQualityPlaylists.isEmpty, content.hotPlaylists.isEmpty, content.toplists.isEmpty,
           content.officialPlaylists.isEmpty, content.chinesePlaylists.isEmpty {
            curatedTab.emptyViewTitleVariants = neteasePluginAbsent
                ? pluginAbsentEmptyTitles
                : ["暂无精选歌单"]
        }
    }

    /// Refreshes the Roaming tab on CarPlay. Logged-in users get the FM template
    /// with the currently playing track row plus the action button (Start Roaming /
    /// Next / Resume Roaming). Logged-out users see an empty view prompting them
    /// to sign in to NetEase Music first.
    private func updateFMTab() {
        guard let fmTab else { return }
        let loggedIn = AccountStore.shared.isLoggedIn
        if !loggedIn {
            fmTab.updateSections([])
            fmTab.emptyViewTitleVariants = neteasePluginAbsent
                ? pluginAbsentEmptyTitles
                : [String(localized: "请先登录网易云音乐")]
            return
        }
        let player = PlayerService.shared
        let sections = CarPlayTemplateFactory.fmSection(
            isFMMode: player.isFMMode,
            isPlaying: player.isPlaying,
            currentTrack: player.currentTrack,
            onActionTap: { [weak self] in self?.handleFMTap() }
        )
        fmTab.updateSections(sections)
        fmTab.emptyViewTitleVariants = ["正在加载…"]
    }

    /// What happens when the driver taps the FM tab's action button, depending
    /// on what the player is doing right now:
    /// - FM mode is off entirely → fire `startFM()` to begin a fresh roaming
    ///   session (fetches recommendations from NetEase and starts playing).
    /// - FM mode is on and we're playing → skip ahead via `fmNext()`. We
    ///   intentionally don't reuse `next()` here because FM doesn't use the
    ///   normal queue — its tracks are pulled one batch at a time from
    ///   NetEase's recommendation API, and CPNowPlayingTemplate's built-in
    ///   "next" button doesn't know about that semantics. Putting the skip
    ///   right on the FM tab keeps the driver's intent obvious.
    /// - FM mode is on but we're paused → just resume with `togglePlayPause()`.
    ///   Using `startFM()` here would wipe the FM queue and start a brand-new
    ///   session, which is definitely not what the driver wants when they
    ///   just hit pause and are tapping to come back.
    private func handleFMTap() {
        let player = PlayerService.shared
        if !player.isFMMode {
            player.startFM()
        } else if player.isPlaying {
            player.fmNext()
        } else {
            player.togglePlayPause()
        }
    }

    /// Refreshes the Library tab: pulls `userPlaylists` from `AccountStore` and renders 3 sections.
    private func updateLibraryTab() {
        guard let libraryTab else { return }
        let account = AccountStore.shared
        guard account.isLoggedIn else {
            libraryTab.updateSections([])
            libraryTab.emptyViewTitleVariants = neteasePluginAbsent
                ? pluginAbsentEmptyTitles
                : [String(localized: "请先登录网易云音乐")]
            return
        }
        let model = CarPlayLibraryModel(
            liked: account.likedSongsPlaylist,
            created: Array(account.createdPlaylists.prefix(20)),
            subscribed: Array(account.subscribedPlaylists.prefix(20)),
            isLoggedIn: true
        )
        let sections = CarPlayTemplateFactory.librarySections(
            library: model,
            onEntryTap: { [weak self] entry in self?.pushLibraryEntry(entry, liked: model.liked) },
            onPlaylistTap: { [weak self] playlist in self?.pushPlaylistDetail(playlist) }
        )
        libraryTab.updateSections(sections)
        libraryTab.emptyViewTitleVariants = ["暂无内容"]
    }

    /// Tap handler for the four Library entries: pushes the tracks-list template, then renders it once tracks load.
    private func pushLibraryEntry(_ entry: CarPlayLibraryEntry, liked: PlaylistSummary?) {
        let loading = CPListTemplate(title: entry.title, sections: [])
        loading.emptyViewTitleVariants = ["正在加载…"]

        interfaceController?.pushTemplate(loading, animated: true) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                let tracks = await self.fetchTracks(for: entry, liked: liked)
                guard !tracks.isEmpty else {
                    loading.updateSections([])
                    loading.emptyViewTitleVariants = ["暂无曲目"]
                    return
                }
                let detail = CarPlayTemplateFactory.trackListTemplate(
                    title: entry.title,
                    trackCount: tracks.count,
                    tracks: tracks,
                    onPlayAll: { [weak self] in self?.handlePlayAll(entry: entry, liked: liked) },
                    onTrackTap: { [weak self] track, allTracks in self?.handleTrackTap(entry: entry, track: track, allTracks: allTracks, liked: liked) }
                )
                loading.updateSections(detail.sections)
            }
        }
    }

    /// Fetches tracks for a given Library entry. An empty array means "no tracks" or "not logged in".
    private func fetchTracks(for entry: CarPlayLibraryEntry, liked: PlaylistSummary?) async -> [Track] {
        switch entry {
        case .liked:
            guard let liked else { return [] }
            return await content.fetchPlaylistTracks(id: liked.id, name: liked.name)
        case .daily:
            await content.fetchDailyTracks(loggedIn: AccountStore.shared.isLoggedIn)
            return content.dailyTracks
        case .recents:
            await content.fetchRecentsTracks(loggedIn: AccountStore.shared.isLoggedIn)
            return content.recentsTracks
        case .cloud:
            await content.fetchCloudTracks(loggedIn: AccountStore.shared.isLoggedIn)
            return content.cloudTracks
        }
    }

    /// "Play all" handler: routes through `play(context:)` so PlayerService drives its full resolve + load flow.
    private func handlePlayAll(entry: CarPlayLibraryEntry, liked: PlaylistSummary?) {
        switch entry {
        case .liked:
            guard let liked else { return }
            PlayerService.shared.play(context: .playlist(id: liked.id, name: liked.name))
        case .daily:
            PlayerService.shared.play(context: .daily)
        case .recents:
            PlayerService.shared.play(context: .recents)
        case .cloud:
            PlayerService.shared.play(context: .cloud)
        }
    }

    /// Single-track tap handler: passes the full queue so next/prev stay useful.
    private func handleTrackTap(entry: CarPlayLibraryEntry, track: Track, allTracks: [Track], liked: PlaylistSummary?) {
        switch entry {
        case .liked:
            guard let liked else { return }
            PlayerService.shared.play(
                tracks: allTracks,
                source: .playlist(liked.id),
                startAt: track,
                context: .playlist(id: liked.id, name: liked.name)
            )
        case .daily:
            PlayerService.shared.play(
                tracks: allTracks,
                source: .daily,
                startAt: track,
                context: .daily
            )
        case .recents:
            PlayerService.shared.play(
                tracks: allTracks,
                source: .none,
                startAt: track,
                context: .recents
            )
        case .cloud:
            PlayerService.shared.play(
                tracks: allTracks,
                source: .cloud,
                startAt: track,
                context: .cloud
            )
        }
    }

    // MARK: - Radar / album / artist detail

    /// Recommend tab radar tap: `radar.id` is itself a playlist id, so it goes straight through `fetchPlaylistTracks`.
    private func pushRadarPlaylist(_ radar: CarPlayRadarPlaylist) {
        pushTracks(
            title: radar.title,
            load: { [weak self] in
                guard let self else { return nil }
                return await self.content.fetchPlaylistTracks(id: radar.id, name: radar.title)
            },
            context: .playlist(id: radar.id, name: radar.title),
            source: .playlist(radar.id)
        )
    }

    /// Recommend tab album tap: fetch album details, play the whole album or one song.
    private func pushAlbum(_ album: AlbumSummary) {
        pushTracks(
            title: album.name,
            load: {
                try? await LXCatalogService.albumTracks(
                    source: .wy, albumID: String(album.id),
                    name: album.name, artistName: album.artistName)
            },
            context: .album(id: album.id, name: album.name),
            source: .album(album.id)
        )
    }

    /// Recommend tab artist tap: fetch the artist's hot tracks.
    private func pushArtist(_ artist: ArtistSummary) {
        pushTracks(
            title: artist.name,
            load: {
                try? await LXCatalogService.artistTracks(source: .wy, id: String(artist.id))
            },
            context: .artist(id: artist.id, name: artist.name),
            source: .artist(artist.id)
        )
    }

    /// Generic "push tracks" helper: shows an empty template first, then fills it with `trackListTemplate` once tracks load.
    private func pushTracks(
        title: String,
        load: @escaping () async -> [Track]?,
        context: PlayContext,
        source: PlaySource
    ) {
        let loading = CPListTemplate(title: title, sections: [])
        loading.emptyViewTitleVariants = ["正在加载…"]

        interfaceController?.pushTemplate(loading, animated: true) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                guard let tracks = await load(), !tracks.isEmpty else {
                    loading.updateSections([])
                    loading.emptyViewTitleVariants = ["暂无曲目"]
                    return
                }
                let detail = CarPlayTemplateFactory.trackListTemplate(
                    title: title,
                    trackCount: tracks.count,
                    tracks: tracks,
                    onPlayAll: { PlayerService.shared.play(context: context) },
                    onTrackTap: { track, allTracks in
                        PlayerService.shared.play(tracks: allTracks, source: source, startAt: track, context: context)
                    }
                )
                loading.updateSections(detail.sections)
            }
        }
    }

    // MARK: - Playlist detail

    /// Pushes the playlist detail template: empty template with title first, then populated once tracks load.
    private func pushPlaylistDetail(_ playlist: PlaylistSummary) {
        let loading = CPListTemplate(title: playlist.name, sections: [])
        loading.emptyViewTitleVariants = ["正在加载…"]

        interfaceController?.pushTemplate(loading, animated: true) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                let tracks = await self.content.fetchPlaylistTracks(
                    id: playlist.id, name: playlist.name
                )
                let detail = CarPlayTemplateFactory.playlistDetailTemplate(
                    playlist: playlist,
                    tracks: tracks,
                    onPlayAll: {
                        // Play all: route through PlayerService.play(context:) so we reuse the full load + play pipeline.
                        PlayerService.shared.play(context: .playlist(id: playlist.id, name: playlist.name))
                    },
                    onTrackTap: { track, allTracks in
                        // Single track tap: hand over the entire queue so next/prev still work.
                        PlayerService.shared.play(
                            tracks: allTracks,
                            source: .playlist(playlist.id),
                            startAt: track,
                            context: .playlist(id: playlist.id, name: playlist.name)
                        )
                    }
                )
                loading.updateSections(detail.sections)
            }
        }
    }

    /// Pushes the toplist detail template (toplists are just playlists under the hood).
    private func pushToplistDetail(_ toplist: ToplistItem) {
        let loading = CPListTemplate(title: toplist.name, sections: [])
        loading.emptyViewTitleVariants = ["正在加载…"]

        interfaceController?.pushTemplate(loading, animated: true) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                // A toplist's id is just its playlist id.
                let tracks = await self.content.fetchPlaylistTracks(
                    id: toplist.id, name: toplist.name
                )
                let detail = CarPlayTemplateFactory.toplistDetailTemplate(
                    toplist: toplist,
                    tracks: tracks,
                    onPlayAll: {
                        PlayerService.shared.play(context: .playlist(id: toplist.id, name: toplist.name))
                    },
                    onTrackTap: { track, allTracks in
                        PlayerService.shared.play(
                            tracks: allTracks,
                            source: .playlist(toplist.id),
                            startAt: track,
                            context: .playlist(id: toplist.id, name: toplist.name)
                        )
                    }
                )
                loading.updateSections(detail.sections)
            }
        }
    }

    // MARK: - Login-state rebuild

    /// When the account changes, rebuild all tab data (forces a full cache refresh).
    private func rebuildAllTabs() {
        scheduleFullReload(bootstrapIfNeeded: false)
    }

    /// Library-tab-only refresh (fired when `userPlaylists` changes; doesn't trigger another network roundtrip).
    private func refreshLibraryTab() {
        Task { @MainActor in updateLibraryTab() }
    }
}

// MARK: - CPNowPlayingTemplateObserver

// CPNowPlayingTemplateObserver isn't @MainActor-annotated, so the callbacks have to be declared
// nonisolated and hop back onto the main actor themselves.
extension CarPlayConnector: CPNowPlayingTemplateObserver {

    public nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in self.showQueue() }
    }

    public nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in self.showAlbumOrArtistOfCurrentTrack() }
    }
}
#endif

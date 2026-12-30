import SwiftUI
import Observation

/// LX 歌手快照缓存的内存警告回收入口（fix173）：
/// LXArtistDetailViewModel 为文件私有类，回收器经此
/// 内部入口转发。
enum LXArtistSnapshotCacheReclaimer {
    @MainActor static func clearAll() {
        LXArtistDetailViewModel.clearSnapshotCache()
    }
}

@MainActor
@Observable
private final class LXArtistDetailViewModel {
    private(set) var tracks: [Track] = []
    /// 官方总量（build126）：头部计数取平台分页 total；
    /// nil 表示本次响应未带总量，头部如实标注已加载数。
    private(set) var totalSongs: Int?
    private(set) var totalAlbums: Int?
    /// 专辑是否为歌曲派生兜底（计数只是已加载下限）。
    private(set) var albumsDerived = false
    /// 全部歌曲分页上下文（build126）：官方 ID 路线才有
    /// 分页；名字搜索兜底路线无官方分页，totalSongs 为 nil。
    @ObservationIgnored private(set) var pagingSource: LXCatalogPlatform?
    private(set) var pagingArtistID: String?
    /// 官方专辑列表（#97）：专辑/EP 与单曲两分区按曲目数
    /// 分（>1 专辑、≤1 EP 与单曲，曲目数未知归专辑）。
    private(set) var albums: [LXCatalogService.LXArtistAlbum] = []
    private(set) var albumsLoaded = false
    /// 相似歌手（fix170）：插件 getSimilarArtists
    /// 有结果才呈现，无能力/无结果隐藏板块。
    private(set) var similarArtists: [LXCatalogService.LXSimilarArtist] = []
    /// 专辑分页已请求的原始行数（build128）：完整专辑
    /// 页以此为续拉偏移；派生兜底时为 0（无官方分页）。
    private(set) var albumsRawLoaded = 0
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?

    /// 页内搜索全量语料（build131）：tracks 只是
    /// 官方首屏一页（50 首）或名字搜索结果子集，
    /// 搜索只过滤它会误报「没有找到」。搜索展开
    /// 时按官方分页补齐全部歌曲进语料，过滤与
    /// 点播队列都以语料为准；补齐完成前不下
    /// 「没有找到」结论。语料与 tracks 分开：
    /// 名字搜索路线补齐时不改动预览列表与全部
    /// 歌曲页种子口径。
    private(set) var searchCorpus: [Track] = []
    private(set) var isLoadingSearchCorpus = false
    private(set) var searchCorpusExhausted = false
    private(set) var searchCorpusLoadFailed = false
    /// 语料搜索索引（小写 name/album，与语料等
    /// 长、随分页追加增量补齐）。
    @ObservationIgnored private(set) var searchCorpusIndex: [(name: String, album: String)] = []
    @ObservationIgnored private var corpusSource: LXCatalogPlatform?
    @ObservationIgnored private var corpusArtistID: String?
    @ObservationIgnored private var corpusNextOffset = 0
    @ObservationIgnored private var corpusTotal: Int?
    /// 语料补齐代次：load() 重置时递增，旧补齐
    /// 循环在代次变化后退出不写状态。
    @ObservationIgnored private var corpusGeneration = 0
    /// 语料是否已按官方分页序播种（false 表示语料
    /// 暂为名字搜索结果，补齐时先清零再按官方
    /// 分页序重拉）。
    @ObservationIgnored private var corpusIsOfficial = false

    /// 头部计数行（build126）：官方总量优先；取不到时
    /// 显示已加载数并注明口径，不冒充官方全量。
    var detailLine: String? {
        guard !tracks.isEmpty else { return nil }
        let songsPart = totalSongs.map { "\($0) 首歌曲" }
            ?? "已加载 \(tracks.count) 首歌曲"
        guard !albums.isEmpty else { return songsPart }
        let albumsPart = totalAlbums.map { "\($0) 张专辑" }
            ?? ((albumsDerived || albums.count >= 100)
                ? "已加载 \(albums.count) 张专辑" : "\(albums.count) 张专辑")
        return "\(songsPart) · \(albumsPart)"
    }

    var fullAlbums: [LXCatalogService.LXArtistAlbum] {
        albums.filter { !$0.isEPOrSingle }
    }

    var epsAndSingles: [LXCatalogService.LXArtistAlbum] {
        albums.filter { $0.isEPOrSingle }
    }

    func load(source: LXCatalogPlatform, artistName: String, artistID: String? = nil,
              forceRefresh: Bool = false) async {
        guard !isLoading else { return }
        let loadStart = Date()
        let cacheKey = Self.snapshotKey(source: source, artistName: artistName,
                                        artistID: artistID)
        // 同歌手短时缓存（fix173 提速）：10 分钟内
        // 重进同歌手页直接上屏缓存快照，不重拉；
        // 手动刷新（forceRefresh）绕过缓存。
        if !forceRefresh, let cached = Self.snapshotCache[cacheKey],
           Date().timeIntervalSince(cached.storedAt) < 600 {
            applySnapshot(cached.snapshot)
            PlaylistLoadTiming.log(
                category: "歌手详情", message: "LX 歌手页缓存命中",
                detail: "歌手：\(artistName) · 平台：\(source.rawValue) · 歌曲：\(tracks.count) · 专辑：\(albums.count) · 缓存龄：\(Int(Date().timeIntervalSince(cached.storedAt)))s")
            return
        }
        isLoading = true
        hasLoaded = false
        errorMessage = nil
        totalSongs = nil
        totalAlbums = nil
        albumsDerived = false
        albumsRawLoaded = 0
        albumsLoaded = false
        similarArtists = []
        pagingSource = nil
        pagingArtistID = nil
        corpusGeneration &+= 1
        searchCorpus = []
        searchCorpusIndex = []
        searchCorpusExhausted = false
        searchCorpusLoadFailed = false
        isLoadingSearchCorpus = false
        corpusSource = nil
        corpusArtistID = nil
        corpusNextOffset = 0
        corpusTotal = nil
        corpusIsOfficial = false
        defer {
            isLoading = false
            hasLoaded = true
            // 只缓存完整落地的快照：中途取消/部分
            // 板块未齐时不写缓存，避免把残缺页钉住
            // 10 分钟。
            if !tracks.isEmpty, albumsLoaded {
                Self.storeSnapshot(makeSnapshot(), for: cacheKey)
            }
            PlaylistLoadTiming.log(
                category: "歌手详情", message: "LX 歌手页加载完成",
                detail: "歌手：\(artistName) · 平台：\(source.rawValue) · 总耗时：\(PlaylistLoadTiming.milliseconds(since: loadStart))ms · 歌曲：\(tracks.count) · 专辑：\(albums.count) · 相似：\(similarArtists.count)")
        }

        // 带官方 ID 进入（搜索真结果/收藏）：走
        // 官方全部歌曲分页接口首屏（build126），带回官方
        // 总量；未命中再回退按名字搜索。
        if let artistID, !artistID.isEmpty {
            let page = await LXCatalogService.artistSongsPage(
                source: source, artistID: artistID, offset: 0, limit: 50)
            if !page.tracks.isEmpty {
                tracks = page.tracks
                totalSongs = page.total
                pagingSource = source
                pagingArtistID = artistID
                seedCorpusOfficial(page: page, source: source, artistID: artistID)
                publishFirstScreen(start: loadStart, artistName: artistName,
                                   route: "官方分页")
                async let albumsDone: Void = loadAlbums(
                    source: source, artistName: artistName, artistID: artistID)
                async let similarDone: Void = loadSimilar(
                    source: source, artistID: artistID)
                _ = await (albumsDone, similarDone)
                return
            }
        }
        do {
            let results = try await LXCatalogService.search(artistName, platform: source, limit: 100)
            let target = Self.normalized(artistName)
            let exactMatches = results.filter { track in
                track.artists.contains { artist in
                    let value = Self.normalized(artist.name)
                    guard !value.isEmpty, !target.isEmpty else { return value == target }
                    return value == target || value.contains(target) || target.contains(value)
                }
            }
            if !exactMatches.isEmpty {
                tracks = exactMatches
            } else {
                // QQ sometimes returns artist aliases or omits the
                // artist field on part of a valid result. Keeping the
                // provider-ranked response is preferable to a blank artist
                // page, and it still stays inside the selected source.
                let relevantMatches = results.filter { track in
                    let searchable = Self.normalized("\(track.name) \(track.artistNames)")
                    return !target.isEmpty && searchable.contains(target)
                }
                tracks = relevantMatches.isEmpty ? results : relevantMatches
            }
        } catch {
            tracks = []
            errorMessage = "暂时无法读取该音源的歌手歌曲"
        }
        // 名字搜索路线先上屏搜索结果（fix173）：官方
        // ID 解析与官方首屏补拉在后台进行，首屏可
        // 点播不等补拉完成。
        publishFirstScreen(start: loadStart, artistName: artistName,
                           route: "名字搜索")
        // 名字搜索路线拿到歌曲后，用歌曲带出的官方 ID
        // 补拉热门与专辑（官方优先，派生兜底）。
        if !tracks.isEmpty {
            var resolved = artistID
                ?? LXCatalogService.artistID(fromTracks: tracks, name: artistName)
            if resolved == nil {
                resolved = await LXCatalogService.resolveArtistID(source: source, name: artistName)
            }
            if let resolved, resolved != artistID {
                let page = await LXCatalogService.artistSongsPage(
                    source: source, artistID: resolved, offset: 0, limit: 50)
                if !page.tracks.isEmpty {
                    tracks = page.tracks
                    totalSongs = page.total
                    pagingSource = source
                    pagingArtistID = resolved
                    seedCorpusOfficial(page: page, source: source, artistID: resolved)
                    publishFirstScreen(start: loadStart, artistName: artistName,
                                       route: "官方补拉")
                }
            }
            if !corpusIsOfficial {
                // 名字搜索路线：语料暂以搜索结果播种，
                // 搜索补齐时再尝试解析官方 ID 按官方
                // 分页序重拉（build131）。
                searchCorpus = tracks
                searchCorpusIndex = tracks.map {
                    ($0.name.lowercased(), $0.album.name.lowercased())
                }
            }
            async let albumsDone: Void = loadAlbums(
                source: source, artistName: artistName, artistID: resolved)
            async let similarDone: Void = loadSimilar(
                source: source, artistID: resolved)
            _ = await (albumsDone, similarDone)
        }
    }

    /// 首屏发布（fix173）：热门单曲一落地就解除
    /// 整页加载门，专辑/相似/简介渐进填充；首屏
    /// 可点播耗时打分段日志供真机判定。
    private func publishFirstScreen(start: Date, artistName: String, route: String) {
        guard !tracks.isEmpty, !hasLoaded else { return }
        hasLoaded = true
        PlaylistLoadTiming.log(
            category: "歌手详情", message: "LX 歌手页首屏可点播",
            detail: "歌手：\(artistName) · 路线：\(route) · 耗时：\(PlaylistLoadTiming.milliseconds(since: start))ms · 首屏歌曲：\(tracks.count) · 总量：\(totalSongs.map(String.init) ?? "未知")")
    }

    // MARK: - 短时快照缓存（fix173）

    private struct Snapshot {
        var tracks: [Track]
        var totalSongs: Int?
        var totalAlbums: Int?
        var albumsDerived: Bool
        var pagingSource: LXCatalogPlatform?
        var pagingArtistID: String?
        var albums: [LXCatalogService.LXArtistAlbum]
        var albumsLoaded: Bool
        var similarArtists: [LXCatalogService.LXSimilarArtist]
        var albumsRawLoaded: Int
        var searchCorpus: [Track]
        var searchCorpusIndex: [(name: String, album: String)]
        var searchCorpusExhausted: Bool
        var corpusSource: LXCatalogPlatform?
        var corpusArtistID: String?
        var corpusNextOffset: Int
        var corpusTotal: Int?
        var corpusIsOfficial: Bool
    }

    @ObservationIgnored
    private static var snapshotCache: [String: (snapshot: Snapshot, storedAt: Date)] = [:]

    /// 驻留上限（fix173 内存）：最多 6 位歌手快照，
    /// 超限淘汰最旧；快照含全量曲目与语料数组，
    /// 无界驻留随浏览歌手数线性涨内存。
    private static func storeSnapshot(_ snapshot: Snapshot, for key: String) {
        snapshotCache[key] = (snapshot, Date())
        while snapshotCache.count > 6,
              let oldest = snapshotCache.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            snapshotCache[oldest] = nil
        }
    }

    /// 内存警告回收（经 LXArtistSnapshotCacheReclaimer
    /// 转发，类本身为文件私有）。
    static func clearSnapshotCache() {
        snapshotCache.removeAll()
    }

    private static func snapshotKey(source: LXCatalogPlatform, artistName: String,
                                    artistID: String?) -> String {
        let idPart = (artistID?.isEmpty == false) ? artistID! : "name:\(artistName)"
        return "\(source.rawValue)|\(idPart)"
    }

    private func makeSnapshot() -> Snapshot {
        Snapshot(tracks: tracks, totalSongs: totalSongs, totalAlbums: totalAlbums,
                 albumsDerived: albumsDerived, pagingSource: pagingSource,
                 pagingArtistID: pagingArtistID, albums: albums,
                 albumsLoaded: albumsLoaded, similarArtists: similarArtists,
                 albumsRawLoaded: albumsRawLoaded, searchCorpus: searchCorpus,
                 searchCorpusIndex: searchCorpusIndex,
                 searchCorpusExhausted: searchCorpusExhausted,
                 corpusSource: corpusSource, corpusArtistID: corpusArtistID,
                 corpusNextOffset: corpusNextOffset, corpusTotal: corpusTotal,
                 corpusIsOfficial: corpusIsOfficial)
    }

    private func applySnapshot(_ snapshot: Snapshot) {
        corpusGeneration &+= 1
        tracks = snapshot.tracks
        totalSongs = snapshot.totalSongs
        totalAlbums = snapshot.totalAlbums
        albumsDerived = snapshot.albumsDerived
        pagingSource = snapshot.pagingSource
        pagingArtistID = snapshot.pagingArtistID
        albums = snapshot.albums
        albumsLoaded = snapshot.albumsLoaded
        similarArtists = snapshot.similarArtists
        albumsRawLoaded = snapshot.albumsRawLoaded
        searchCorpus = snapshot.searchCorpus
        searchCorpusIndex = snapshot.searchCorpusIndex
        searchCorpusExhausted = snapshot.searchCorpusExhausted
        searchCorpusLoadFailed = false
        isLoadingSearchCorpus = false
        corpusSource = snapshot.corpusSource
        corpusArtistID = snapshot.corpusArtistID
        corpusNextOffset = snapshot.corpusNextOffset
        corpusTotal = snapshot.corpusTotal
        corpusIsOfficial = snapshot.corpusIsOfficial
        errorMessage = nil
        isLoading = false
        hasLoaded = true
    }

    /// 相似歌手加载（fix170）：有官方 ID 才问插件；
    /// 无结果保持空数组，视图隐藏板块。
    private func loadSimilar(source: LXCatalogPlatform, artistID: String?) async {
        guard let artistID, !artistID.isEmpty else { return }
        let start = Date()
        similarArtists = await LXCatalogService.similarArtists(
            source: source, artistID: artistID)
        PlaylistLoadTiming.log(
            category: "歌手详情", message: "LX 相似歌手耗时",
            detail: "平台：\(source.rawValue) · 耗时：\(PlaylistLoadTiming.milliseconds(since: start))ms · 数量：\(similarArtists.count)")
    }

    /// 官方首屏播种搜索语料（build131）：语料即
    /// 官方第一页，续拉偏移按原始行数推进；耗尽
    /// 以服务层 hasMore 为准（fix170：插件单批可
    /// 小于页大小，按原始行数判耗尽会误停）。
    private func seedCorpusOfficial(
        page: (tracks: [Track], total: Int?, rawCount: Int, hasMore: Bool),
        source: LXCatalogPlatform, artistID: String
    ) {
        // 代次递增（复核 P2-6）：load 进行中用户
        // 展开搜索启动的补齐循环与种子并发写语料
        // 时，旧循环在代次变化后退出，种子为准。
        corpusGeneration &+= 1
        isLoadingSearchCorpus = false
        searchCorpus = page.tracks
        searchCorpusIndex = page.tracks.map {
            ($0.name.lowercased(), $0.album.name.lowercased())
        }
        corpusSource = source
        corpusArtistID = artistID
        corpusNextOffset = page.rawCount > 0 ? page.rawCount : page.tracks.count
        corpusTotal = page.total
        corpusIsOfficial = true
        searchCorpusExhausted = page.tracks.isEmpty || !page.hasMore
    }

    /// 页内搜索全量补齐（build131）：按官方全部
    /// 歌曲分页（与全部歌曲页同一耗尽口径：空页
    /// 或原始行数不足 50）拉到耗尽，逐页发布、
    /// 索引增量补齐。名字搜索路线先解析官方 ID，
    /// 解析到则语料清零按官方分页序重拉；解析
    /// 不到则以已加载搜索集为全量（无官方分页
    /// 可补，如实耗尽）。空页且总量未达/未知判
    /// 失败给重试，不误报「没有找到」。
    func loadSearchCorpus(source: LXCatalogPlatform, artistName: String) async {
        guard !isLoadingSearchCorpus, !searchCorpusExhausted else { return }
        let generation = corpusGeneration
        isLoadingSearchCorpus = true
        searchCorpusLoadFailed = false
        defer {
            if generation == corpusGeneration { isLoadingSearchCorpus = false }
        }

        if corpusArtistID == nil {
            // 解析官方 ID（瞬时失败重试一次，复核
            // P2-5）：两次都无结果视为确无官方分页，
            // 以名字搜索集为全量如实耗尽。
            var resolved = await LXCatalogService.resolveArtistID(
                source: source, name: artistName)
            if resolved == nil {
                resolved = await LXCatalogService.resolveArtistID(
                    source: source, name: artistName)
            }
            guard generation == corpusGeneration else { return }
            guard let resolved else {
                searchCorpusExhausted = true
                return
            }
            corpusSource = source
            corpusArtistID = resolved
        }
        guard let corpusSource, let corpusArtistID else {
            searchCorpusExhausted = true
            return
        }

        // 名字搜索种子转官方语料（复核 P2-3）：首
        // 页成功落地后才替换语料，首屏失败保留
        // 种子匹配结果并走失败重试，不先清后拉。
        if !corpusIsOfficial {
            let first = await fetchCorpusPage(
                source: corpusSource, artistID: corpusArtistID, offset: 0)
            guard generation == corpusGeneration else { return }
            if first.failed {
                searchCorpusLoadFailed = true
                return
            }
            searchCorpus = first.tracks
            searchCorpusIndex = first.tracks.map {
                ($0.name.lowercased(), $0.album.name.lowercased())
            }
            corpusNextOffset = first.rawCount > 0 ? first.rawCount : first.tracks.count
            corpusTotal = first.total
            corpusIsOfficial = true
            if first.exhausted {
                searchCorpusExhausted = true
                return
            }
        }

        var seen = Set(searchCorpus.map(\.playbackKey))
        var fetchedAnyPage = corpusNextOffset > 0
        // 页数上限防失控（50 首/页 × 200 页）。
        for _ in 0..<200 {
            if Task.isCancelled || generation != corpusGeneration { return }
            let page = await fetchCorpusPage(
                source: corpusSource, artistID: corpusArtistID,
                offset: corpusNextOffset)
            guard generation == corpusGeneration else { return }
            if page.failed {
                searchCorpusLoadFailed = true
                return
            }
            if let total = page.total { corpusTotal = total }
            if page.tracks.isEmpty && page.rawCount == 0 {
                // 空页判定（复核 P2-4）：已成功拉过
                // 页或已达官方总量为真耗尽；从未拉
                // 成且总量未达/未知（接口失败同形）
                // 判失败可重试。
                if fetchedAnyPage
                    || (corpusTotal.map { corpusNextOffset >= $0 } ?? false) {
                    searchCorpusExhausted = true
                } else {
                    searchCorpusLoadFailed = true
                }
                return
            }
            fetchedAnyPage = true
            corpusNextOffset += page.rawCount > 0 ? page.rawCount : page.tracks.count
            let fresh = page.tracks.filter { seen.insert($0.playbackKey).inserted }
            if !fresh.isEmpty {
                searchCorpus.append(contentsOf: fresh)
                searchCorpusIndex += fresh.map {
                    ($0.name.lowercased(), $0.album.name.lowercased())
                }
            }
            if page.exhausted {
                searchCorpusExhausted = true
                return
            }
        }
        PlaylistLoadTiming.log(
            category: "歌手详情", message: "LX 歌手搜索语料触及页数上限",
            detail: "歌手：\(artistName) · 已加载：\(searchCorpus.count)")
        searchCorpusExhausted = true
    }

    /// 语料分页拉取（复核 P1-1）：QQ 走 LX 分页
    /// 入口；网易云走 LX 歌手歌曲入口（阶段4 插件
    /// 单路，artistSongsPage 对 .wy 恒回空页，不能
    /// 用）。failed 只认接口抛错；QQ 空页由调用方
    /// 按已拉页数判定。
    private func fetchCorpusPage(
        source: LXCatalogPlatform, artistID: String, offset: Int
    ) async -> (tracks: [Track], total: Int?, rawCount: Int,
                exhausted: Bool, failed: Bool) {
        switch source {
        case .tx, .qs, .kg, .kw:
            let page = await LXCatalogService.artistSongsPage(
                source: source, artistID: artistID, offset: offset, limit: 50)
            return (page.tracks, page.total, page.rawCount,
                    page.tracks.isEmpty || !page.hasMore, false)
        case .wy:
            guard let numericID = Int(artistID) else {
                return ([], nil, 0, true, false)
            }
            do {
                let page = try await LXCatalogService.artistSongs(
                    artistID: numericID, limit: 50, offset: offset)
                return (page.tracks, page.total, page.rawCount,
                        !(page.more ?? false) || page.tracks.isEmpty, false)
            } catch {
                return ([], nil, 0, false, true)
            }
        case .aggregate:
            return ([], nil, 0, true, false)
        }
    }

    /// 专辑分区数据：官方专辑列表优先；官方未返回时从
    /// 已加载歌曲按专辑聚合派生（曲目数为已加载下限，
    /// 仅作兜底呈现，不冒充官方全量）。
    private func loadAlbums(source: LXCatalogPlatform, artistName: String,
                            artistID: String?) async {
        albumsLoaded = false
        let albumsStart = Date()
        var official: [LXCatalogService.LXArtistAlbum] = []
        var pageCount = 0
        if let artistID, !artistID.isEmpty {
            // 专辑分页拉全（build127）：原实现只拉首屏
            // 一页，QQ 页大小参数修复前每页只回 30 张、
            // 专辑 >30 的歌手被截断。按原始行数推进
            // offset、专辑 id 去重累积，拉到官方总量
            // 或不足页/空页为止（上限 20 页防失控）。
            // fix173 渐进发布：每页到达即上屏已拉部分，
            // 后续分页不阻塞首屏与专辑区首现。
            var offset = 0
            var seen = Set<String>()
            for _ in 0..<20 {
                let page = await LXCatalogService.artistAlbumsPage(
                    source: source, artistID: artistID, offset: offset, limit: 100)
                pageCount += 1
                if totalAlbums == nil { totalAlbums = page.total }
                for album in page.albums where seen.insert(album.id).inserted {
                    official.append(album)
                }
                offset += page.rawCount
                albumsRawLoaded = offset
                if !official.isEmpty {
                    albums = official
                    albumsDerived = false
                }
                if pageCount == 1 {
                    PlaylistLoadTiming.log(
                        category: "歌手详情", message: "LX 专辑首屏耗时",
                        detail: "歌手：\(artistName) · 平台：\(source.rawValue) · 耗时：\(PlaylistLoadTiming.milliseconds(since: albumsStart))ms · 首屏专辑：\(official.count) · 总量：\(totalAlbums.map(String.init) ?? "未知")")
                }
                if page.rawCount == 0 { break }
                if let total = totalAlbums, offset >= total { break }
                if totalAlbums == nil, page.rawCount < 100 { break }
            }
            albumsRawLoaded = offset
        }
        if !official.isEmpty {
            albums = official
            albumsDerived = false
        } else {
            albums = Self.derivedAlbums(from: tracks, source: source, artistName: artistName)
            albumsDerived = true
            totalAlbums = nil
        }
        albumsLoaded = true
        PlaylistLoadTiming.log(
            category: "歌手详情", message: "LX 专辑全量耗时",
            detail: "歌手：\(artistName) · 平台：\(source.rawValue) · 耗时：\(PlaylistLoadTiming.milliseconds(since: albumsStart))ms · 页数：\(pageCount) · 专辑：\(albums.count) · 派生兜底：\(albumsDerived)")
    }

    private static func derivedAlbums(from tracks: [Track], source: LXCatalogPlatform,
                                      artistName: String) -> [LXCatalogService.LXArtistAlbum] {
        var order: [String] = []
        var grouped: [String: (name: String, cover: String?, count: Int, id: String)] = [:]
        for track in tracks {
            let albumName = track.album.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !albumName.isEmpty else { continue }
            let albumID = track.sourceMetadata["albumId"]
                ?? track.sourceMetadata["albumMid"]
                ?? (track.album.id > 0 ? String(track.album.id) : albumName)
            let key = "\(albumID)|\(albumName)"
            if grouped[key] == nil {
                order.append(key)
                grouped[key] = (albumName, track.album.picUrl, 0, albumID)
            }
            grouped[key]?.count += 1
            if grouped[key]?.cover == nil { grouped[key]?.cover = track.album.picUrl }
        }
        return order.compactMap { key in
            guard let value = grouped[key] else { return nil }
            // 派生计数只是已加载下限：≥2 可断定是专辑；
            // 只加载到 1 首时曲目数未知（nil 归专辑分区），
            // 不冒充 EP/单曲判定。
            return LXCatalogService.LXArtistAlbum(
                id: value.id, name: value.name, coverURL: value.cover,
                songCount: value.count >= 2 ? value.count : nil,
                artistName: artistName, source: source)
        }
    }

    private static func normalized(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { !$0.isWhitespace }
    }
}

/// Source-native artist results. Unlike the NetEase artist page, this view
/// keeps the selected LX catalogue attached to both search and playback.
/// Layout mirrors the NetEase artist page (full-bleed hero, glass buttons,
/// preview list). Follow syncs through the platform's official endpoint
/// where one exists （网易云/QQ） and mirrors into the local
///收藏歌手 list; sources without an official follow endpoint stay
/// local-only with honest copy. Album / EP sections load the
/// platform's official singer-album endpoints (#97), falling back
/// to albums derived from the loaded tracks; similar artists
/// render only when the plugin returns them (fix170).
struct LXArtistDetailView: View {
    let source: LXCatalogPlatform
    let artistName: String
    let avatarURL: String?
    /// 收藏歌手带平台 ID；为空时退回按名字搜索。
    var artistID: String? = nil

    @State private var model = LXArtistDetailViewModel()
    private var player: PlayerService { PlayerService.shared }
    private var favorites = FavoritesStore.shared
    private var cloudFavorites = CloudFavoriteStore.shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var pageWidth: CGFloat = 0
    @State private var searchQuery = ""
    @State private var searchExpanded = false
    @State private var immersiveIsLight = false
    @State private var scrollTopInset: CGFloat = 0
    @State private var showInfo = false
    /// Official artist id resolved from tracks / catalogue search when the
    /// entry did not carry one.
    @State private var resolvedArtistID: String?
    /// Follow state shown by menu + hero; nil while the official state is
    /// still being read back.
    @State private var followState: Bool?
    @State private var followBusy = false
    /// Official biography (or honest basic-info fallback) for the
    /// info sheet; nil until the brief load finishes, during which
    /// the sheet shows the same basic-info fallback.
    @State private var artistBrief: String?

    private var effectiveArtistID: String? {
        if let artistID, !artistID.isEmpty { return artistID }
        // 模型官方分页 ID（fix173）：load 已解析时
        // 直接复用，关注/简介不再重复解析。
        if let paging = model.pagingArtistID, !paging.isEmpty { return paging }
        return resolvedArtistID
    }

    private var hasOfficialFollow: Bool {
        OfficialCollectionsService.hasOfficialAccount(source)
    }

    private var localFollowKey: String {
        effectiveArtistID ?? "name:\(artistName)"
    }

    private var isFollowed: Bool {
        // 本地意图优先：待同步意图 > 官方回读/本地镜像。
        if let intent = PendingFavoriteSyncStore.shared.intent(
            kind: .artist, source: source.rawValue, providerID: localFollowKey) {
            return intent
        }
        return (followState ?? false)
            || favorites.contains(kind: .artist, source: source.rawValue,
                                  providerID: localFollowKey)
    }

    private var isCompact: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone || horizontalSizeClass == .compact || (pageWidth > 0 && pageWidth < 760)
        #else
        return false
        #endif
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        searchExpanded && !trimmedQuery.isEmpty
    }

    /// 背景与 Hero 共用的歌手照片：入口头像优先，
    /// 没有时从歌曲的歌手图、再退到专辑封面里取，
    /// 保证所有平台入口的背景都跟着照片走。
    private var resolvedImageURL: URL? {
        if let avatarURL, !avatarURL.isEmpty {
            return avatarURL.resizedImageURL(1024)
        }
        let target = artistName.lowercased()
        for track in model.tracks {
            for artist in track.artists {
                let name = artist.name.lowercased()
                if name == target || name.contains(target) || target.contains(name),
                   let pic = artist.picUrl, !pic.isEmpty {
                    return pic.resizedImageURL(1024)
                }
            }
        }
        return model.tracks.first?.album.picUrl?.resizedImageURL(1024)
    }

    /// 搜索过滤数据源（build131）：全量语料
    /// searchCorpus（官方分页补齐中随到随过滤），
    /// 不再只过滤首屏 tracks。索引预小写化，
    /// 逐键只做 contains 扫描。
    private var filteredTracks: [Track] {
        guard isSearching else { return model.tracks }
        let query = trimmedQuery.lowercased()
        return zip(model.searchCorpus, model.searchCorpusIndex).compactMap { track, index in
            index.name.contains(query) || index.album.contains(query) ? track : nil
        }
    }

    /// 搜索全量是否已可下结论：语料分页耗尽且
    /// 专辑已加载。任一未完时空结果只呈现加载
    /// 态，不呈现「没有找到」。
    private var searchCorpusComplete: Bool {
        model.searchCorpusExhausted && model.albumsLoaded
    }

    init(
        source: LXCatalogPlatform,
        artistName: String,
        avatarURL: String? = nil,
        artistID: String? = nil
    ) {
        self.source = source
        self.artistName = artistName
        self.avatarURL = avatarURL
        self.artistID = artistID
    }

    var body: some View {
        GeometryReader { geometry in
            // 顶栏分享内容与菜单项在页面层算一次（详情页
            // 滑动治理）：折叠进度逐帧变化时顶栏闭包
            // 不再重建 URL、菜单数组与导出文本。
            let topBarShareContent = OfficialShareLinkBuilder.artistContent(
                                        platform: source,
                                        id: effectiveArtistID ?? "",
                                        name: artistName,
                                        coverURL: avatarURL?.resizedImageURL(512)
                                    )
            let topBarMenuItems = menuItems
            // 内容层尊重安全区：只有背景（ArtistFusedBackground 内部
            // ignoresSafeArea）与滚动区帧（detailFullBleedScroll）
            // 延伸到屏幕边缘，顶栏与内容留在安全区内。
            ZStack(alignment: .top) {
                ArtistFusedBackground(imageURL: resolvedImageURL, isLight: $immersiveIsLight)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.wide) {
                        hero(pageWidth: geometry.size.width)

                        if model.isLoading && !model.hasLoaded {
                            ProgressView()
                                .tint(.primary)
                                .frame(maxWidth: .infinity, minHeight: 280)
                        } else if let errorMessage = model.errorMessage, model.tracks.isEmpty {
                            ErrorStateView(message: errorMessage) {
                                Task { await model.load(source: source, artistName: artistName, artistID: artistID) }
                            }
                            .frame(minHeight: 280)
                        } else if model.tracks.isEmpty {
                            EmptyStateView(icon: "person.crop.circle", title: "该音源没有返回此歌手的歌曲")
                                .frame(minHeight: 280)
                        } else if isSearching && filteredTracks.isEmpty
                            && filteredAlbums(model.fullAlbums).isEmpty
                            && filteredAlbums(model.epsAndSingles).isEmpty {
                            // 搜索空态（build131）：全量未
                            // 补齐只呈现加载态，补齐失败给
                            // 重试，全部补齐仍无匹配才呈现
                            // 「没有找到」；专辑有匹配时不进
                            // 此分支（旧实现只看歌曲会把专辑
                            // 匹配一并藏掉）。
                            if model.searchCorpusLoadFailed {
                                VStack(spacing: Theme.Spacing.lg) {
                                    Text("全部歌曲加载失败")
                                        .font(AppFont.font(.subheadline))
                                        .foregroundStyle(.secondary)
                                    Button("重新加载") {
                                        Task {
                                            await model.loadSearchCorpus(
                                                source: source, artistName: artistName)
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                .frame(maxWidth: .infinity, minHeight: 260)
                            } else if !searchCorpusComplete {
                                VStack(spacing: Theme.Spacing.xl) {
                                    ProgressView()
                                    Text("正在载入全部歌曲…")
                                        .font(AppFont.font(size: 14, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 260)
                            } else {
                                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关内容")
                                    .frame(minHeight: 260)
                            }
                        } else {
                            if !isSearching || !filteredTracks.isEmpty {
                                songsSection
                            }
                            albumSections
                            if !isSearching {
                                similarSection
                            }
                            if isSearching && model.isLoadingSearchCorpus {
                                HStack(spacing: Theme.Spacing.md) {
                                    ProgressView()
                                    Text("正在载入全部歌曲…")
                                        .font(AppFont.font(.footnote))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, Theme.Spacing.xl)
                            }
                        }

                        PlayerClearanceSpacer()
                    }
                    // 内容宽度钉死为页面宽，任何子视图的固有尺寸
                    // 都不能把画布撑出屏幕。
                    .frame(width: geometry.size.width)
                    // 补偿滚动区顶部内容 inset，Hero 顶到屏幕最上沿。
                    .padding(.top, -scrollTopInset)
                    .padding(.bottom, Theme.Layout.contentInset)
                }
                .detailFullBleedScroll(topInset: $scrollTopInset)
                // 折叠锚点：大名静止顶边按照片高估算
                // （照片高 - 180）。
                .detailTopBarCollapseHost(pageWidth: geometry.size.width, safeAreaTop: geometry.safeAreaInsets.top, heroTitleTop: (isCompact ? 580 : 560) - 180) { progress in

                ArtistTopBar(
                    searchQuery: $searchQuery,
                    searchExpanded: $searchExpanded,
                    pageWidth: geometry.size.width,
                    title: artistName,
                    collapseProgress: progress,
                    shareContent: topBarShareContent,
                    menuItems: topBarMenuItems,
                    onBack: { dismiss() }
                )
                }
            }
            .onAppear { pageWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { pageWidth = $0 }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .detailScrollAuraHost()
        .artistNavigationChromeHidden()
        .task(id: "\(source.rawValue)-\(artistID ?? artistName)") {
            await model.load(source: source, artistName: artistName, artistID: artistID)
            // 关注状态与简介并行（fix173）：先一次性
            // 解析官方 ID（优先复用模型分页 ID），再
            // 两路并发，不串行等待。
            await resolveArtistIDIfNeeded()
            async let followDone: Void = refreshFollowState()
            async let briefDone: Void = loadBrief()
            _ = await (followDone, briefDone)
        }
        .onChange(of: searchExpanded) { _, expanded in
            // 搜索展开即补齐全部歌曲（build131）。
            if expanded {
                Task {
                    await model.loadSearchCorpus(source: source, artistName: artistName)
                }
            }
        }
        .sheet(isPresented: $showInfo) {
            ArtistInfoSheet(
                name: artistName,
                imageURL: resolvedImageURL,
                alias: source.displayName,
                detailLine: model.detailLine,
                // 官方简介未到之前先给官方目录基本信息，
                // 不再显示「暂无艺人简介」。
                brief: artistBrief ?? LXCatalogService.basicArtistInfo(
                    source: source, name: artistName, tracks: model.tracks)
            )
        }
    }

    // MARK: - Follow (official sync + local mirror)

    /// Resolves the official artist id when the entry did not carry
    /// one. Order: (1) the loaded tracks' artist refs — QQ mid /
    /// NetEase ids now ride on the songs themselves; (2) the
    /// platform's official singer/song search
    /// (LXCatalogService.resolveArtistID, exact-name verified).
    /// Follow only proceeds when one route identifies the singer.
    private func resolveArtistIDIfNeeded() async {
        guard effectiveArtistID == nil else { return }
        if let id = LXCatalogService.artistID(fromTracks: model.tracks, name: artistName) {
            resolvedArtistID = id
            return
        }
        resolvedArtistID = await LXCatalogService.resolveArtistID(source: source, name: artistName)
    }

    /// Loads the official biography for the info sheet. Resolves
    /// the singer id first (same routes as follow), then asks the
    /// platform's official detail endpoint; the service falls back
    /// to official catalogue basic info when no biography exists.
    private func loadBrief() async {
        await resolveArtistIDIfNeeded()
        let start = Date()
        artistBrief = await LXCatalogService.artistBrief(
            source: source, name: artistName,
            artistID: effectiveArtistID, tracks: model.tracks)
        PlaylistLoadTiming.log(
            category: "歌手详情", message: "LX 歌手简介耗时",
            detail: "歌手：\(artistName) · 平台：\(source.rawValue) · 耗时：\(PlaylistLoadTiming.milliseconds(since: start))ms · 有简介：\(artistBrief != nil)")
    }

    /// 回读官方关注状态并对齐本地镜像（有未同步本地
    /// 意图时镜像不覆盖，显示以意图优先）。
    private func refreshFollowState() async {
        await resolveArtistIDIfNeeded()
        guard hasOfficialFollow, OfficialCollectionsService.isLoggedIn(source),
              let id = effectiveArtistID else {
            followState = favorites.contains(kind: .artist, source: source.rawValue,
                                             providerID: localFollowKey)
            return
        }
        guard let state = await OfficialCollectionsService.artistFollowState(
            platform: source, artistID: id, name: artistName) else { return }
        followState = state
        OfficialCollectionsService.mirrorArtist(
            platform: source, artistID: id, name: artistName,
            avatarURL: resolvedImageURL?.absoluteString, followed: state)
        // Drop any stale name-keyed local entry from a logged-out session.
        favorites.setCollected(kind: .artist, source: source.rawValue,
                               providerID: "name:\(artistName)", name: artistName,
                               collected: false)
    }

    private func toggleFollow() {
        guard !followBusy else { return }
        let target = !isFollowed
        followBusy = true
        Task {
            defer { followBusy = false }
            await resolveArtistIDIfNeeded()
            // 本地优先：本地意图立即生效，官方同步失败进
            // 待同步队列（ID 未解析时只做本地 name 键收藏）。
            OfficialCollectionsService.setEntityCollected(
                kind: .artist, platform: source, providerID: localFollowKey,
                name: artistName, coverURL: resolvedImageURL?.absoluteString,
                subtitle: source.displayName, collected: target)
            followState = target
        }
    }

    // MARK: - … menu (glass card items, all wired to real actions)

    private var menuItems: [ArtistMenuItem] {
        [
            ArtistMenuItem(
                id: "follow",
                title: isFollowed ? "取消关注" : "关注歌手",
                systemImage: isFollowed ? "star.fill" : "star",
                isEnabled: !followBusy
            ) {
                toggleFollow()
            },
            ArtistMenuItem(id: "info", title: "艺人简介", systemImage: "info.circle",
                           showsDividerBefore: true) {
                showInfo = true
            },
            ArtistMenuItem(
                id: "playHot",
                title: "播放热门歌曲",
                systemImage: "play.fill",
                showsDividerBefore: true
            ) {
                if model.tracks.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无热门歌曲"), kind: .failure)
                } else {
                    player.play(tracks: model.tracks, source: .none)
                }
            },
            ArtistMenuItem(
                id: "shuffle",
                title: "随机播放",
                systemImage: "shuffle"
            ) {
                if model.tracks.isEmpty {
                    FeedbackCenter.shared.show(String(localized: "暂无热门歌曲"), kind: .failure)
                } else {
                    player.play(tracks: model.tracks, source: .none,
                                startAtIndex: nil, shuffleOrder: true)
                }
            },
            ArtistMenuItem(
                id: "refresh",
                title: "刷新",
                systemImage: "arrow.clockwise",
                showsDividerBefore: true
            ) {
                if model.isLoading {
                    FeedbackCenter.shared.show(String(localized: "正在刷新"), kind: .info)
                } else {
                    Task {
                        artistBrief = nil
                        await model.load(source: source, artistName: artistName, artistID: artistID,
                                         forceRefresh: true)
                        // 刷新时搜索仍展开：重置后重启
                        // 全量补齐（build131）。
                        if searchExpanded {
                            Task {
                                await model.loadSearchCorpus(
                                    source: source, artistName: artistName)
                            }
                        }
                        await refreshFollowState()
                        await loadBrief()
                        if model.errorMessage != nil {
                            FeedbackCenter.shared.show("刷新失败，已保留当前内容", kind: .failure)
                        } else {
                            FeedbackCenter.shared.show("已刷新", kind: .success)
                        }
                    }
                }
            }
        ]
    }

    // MARK: - Hero / songs

    private func hero(pageWidth: CGFloat) -> some View {
        ArtistHeroView(
            imageURL: resolvedImageURL,
            width: pageWidth,
            name: artistName,
            subtitle: source.displayName,
            detailLine: model.detailLine,
            // 三圆钮居中：简介（i）、播放、收藏（星）。
            // 随机播放圆钮已删，随机播放保留在右上「…」菜单。
            buttons: [
                ArtistHeroButton(id: "info", systemImage: "info", accessibilityLabel: "艺人简介") {
                    showInfo = true
                },
                ArtistHeroButton(id: "play", systemImage: "play.fill", isProminent: true,
                                 isDisabled: model.tracks.isEmpty, accessibilityLabel: "播放热门歌曲") {
                    player.play(tracks: model.tracks, source: .none)
                },
                ArtistHeroButton(id: "follow", systemImage: isFollowed ? "star.fill" : "star",
                                 isDisabled: followBusy,
                                 accessibilityLabel: isFollowed ? "取消关注" : "关注歌手") {
                    toggleFollow()
                }
            ],
            isCompact: isCompact
        )
        .frame(maxWidth: .infinity)
    }

    /// 专辑 / EP 与单曲分区（#97，与网易云歌手页同结构）：
    /// 横滑封面卡，点卡进专辑详情；页内搜索时按专辑名
    /// 过滤。官方与派生均为空且已加载完时给诚实空态。
    @ViewBuilder
    private var albumSections: some View {
        let albums = filteredAlbums(model.fullAlbums)
        let eps = filteredAlbums(model.epsAndSingles)
        if !albums.isEmpty {
            albumShelf(title: "专辑", albums: albums)
        }
        if !eps.isEmpty {
            albumShelf(title: "EP 与单曲", albums: eps)
        }
        if albums.isEmpty, eps.isEmpty, model.albumsLoaded, !isSearching {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                ArtistSectionTitle(title: "专辑")
                    .padding(.horizontal, Theme.Spacing.page)
                Text("该平台暂无此歌手的专辑数据")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.page)
            }
        }
    }

    /// 相似歌手（fix170）：与网易云歌手页同形态
    /// （圆形头像横滑、进同平台歌手页 zoom）；
    /// 插件无结果时整段不渲染。
    @ViewBuilder
    private var similarSection: some View {
        if !model.similarArtists.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxl) {
                ArtistSectionTitle(title: "相似歌手")
                    .padding(.horizontal, Theme.Spacing.page)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Spacing.page) {
                        ForEach(model.similarArtists) { sim in
                            NavigationLink(value: Destination.lxArtist(
                                source: source, name: sim.name,
                                avatarURL: sim.avatarURL, artistID: sim.artistID)) {
                                VStack(spacing: Theme.Spacing.md) {
                                    CachedAsyncImage(url: sim.avatarURL?.resizedImageURL(256))
                                        .frame(width: 88, height: 88)
                                        .clipShape(Circle())
                                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8))
                                        .libraryZoomSource(Destination.lxArtist(
                                            source: source, name: sim.name,
                                            avatarURL: nil, artistID: sim.artistID).zoomSourceID)
                                    Text(sim.name)
                                        .font(AppFont.font(size: 13, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .frame(width: 88)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.interactiveCard)
                            .artistContextMenu(similarArtistMenuModel(sim))
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                }
            }
        }
    }

    /// 相似歌手长按菜单（与发现页 LX 歌手卡同口径）：
    /// 关注走本地优先官方同步，播放走热门曲目。
    private func similarArtistMenuModel(
        _ sim: LXCatalogService.LXSimilarArtist
    ) -> ArtistMenuModel {
        let artistID = sim.artistID.isEmpty || sim.artistID.hasPrefix("name:")
            ? nil : sim.artistID
        let providerID = artistID ?? "name:\(sim.name)"
        return ArtistMenuModel(
            name: sim.name,
            avatarURL: sim.avatarURL?.resizedImageURL(256),
            destination: .lxArtist(source: source, name: sim.name,
                                   avatarURL: sim.avatarURL, artistID: sim.artistID),
            platform: source,
            artistID: artistID,
            isFollowed: {
                OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: source, providerID: providerID,
                    officialState: nil)
            },
            toggleFollow: {
                let target = !OfficialCollectionsService.entityDisplayCollected(
                    kind: .artist, platform: source, providerID: providerID,
                    officialState: nil)
                OfficialCollectionsService.setEntityCollected(
                    kind: .artist, platform: source, providerID: providerID,
                    name: sim.name, coverURL: sim.avatarURL,
                    subtitle: source.displayName, collected: target)
            },
            fetchHotTracks: {
                await ArtistHotTracks.fetch(
                    platform: source, name: sim.name, artistID: artistID)
            },
            shareContent: OfficialShareLinkBuilder.artistContent(
                platform: source, id: artistID ?? "", name: sim.name,
                coverURL: sim.avatarURL?.resizedImageURL(512)))
    }

    private func filteredAlbums(_ albums: [LXCatalogService.LXArtistAlbum]) -> [LXCatalogService.LXArtistAlbum] {
        guard isSearching else { return albums }
        return albums.filter { $0.name.localizedCaseInsensitiveContains(trimmedQuery) }
    }

    private func albumShelf(title: String, albums: [LXCatalogService.LXArtistAlbum]) -> some View {
        // 完整专辑页目的地（build128）：标题箭头与下方
        // 「全部 N 张」条共用；页内搜索时不给目的地
        // （过滤态不冒充全量入口）。派生兜底时种子即
        // 全部、完整页静态呈现不续拉。
        let epOnly = title != "专辑"
        let allAlbums: [LXCatalogService.LXArtistAlbum] = epOnly
            ? model.epsAndSingles : model.fullAlbums
        let destination: Destination? = isSearching ? nil : .lxArtistAlbums(
            source: source,
            artistID: model.albumsDerived ? nil : model.pagingArtistID,
            artistName: artistName,
            title: title,
            albums: allAlbums,
            totalCount: allAlbums.count,
            seedRawOffset: model.albumsRawLoaded,
            epOnly: epOnly,
            backgroundURL: resolvedImageURL)
        return VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            ArtistSectionTitle(title: title, destination: destination)
                .padding(.horizontal, Theme.Spacing.page)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Theme.Spacing.xxl) {
                    ForEach(albums) { album in
                        LXAlbumShelfCard(album: album, source: source,
                                         artistName: artistName,
                                         artistID: artistID)
                    }
                }
                .padding(.horizontal, Theme.Spacing.page)
            }

            if let destination {
                NavigationLink(value: destination) {
                    DetailAllCountBar(text: epOnly
                        ? "全部 \(allAlbums.count) 张 EP 与单曲"
                        : "全部 \(allAlbums.count) 张专辑")
                        .padding(.horizontal, Theme.Spacing.page)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var songsSection: some View {
        if !isCompact && !isSearching {
            padRankingSection
        } else {
            compactSongsSection
        }
    }

    /// iPad 歌曲排行横滑（照 Apple Music 图1）：三行
    /// 一列。LX 专辑数据无发行日期/年份，最新发行列
    /// 与行年份取不到不编，排行占满整行、副标题只
    /// 显示专辑名。
    private var padRankingSection: some View {
        let tracks = Array(model.tracks.prefix(12))
        let destination: Destination? = ((model.totalSongs ?? model.tracks.count) > 12)
            ? .lxArtistAllSongs(source: source, artistID: model.pagingArtistID,
                                tracks: model.tracks,
                                totalCount: model.totalSongs,
                                backgroundURL: resolvedImageURL)
            : nil
        return ArtistPadRankingSection(
            tracks: tracks,
            subtitles: tracks.map(\.album.name),
            destination: destination,
            currentKey: player.currentTrack?.playbackKey,
            onPlay: { index in
                player.play(tracks: model.tracks, source: .none,
                            startAtIndex: index)
            },
            onToggleFavorite: { toggleTrackFavoriteWithToast($0) }
        )
        .padding(.horizontal, Theme.Spacing.page)
    }

    private var compactSongsSection: some View {
        let tracks = isSearching ? filteredTracks : Array(model.tracks.prefix(8))
        let allSongsDestination: Destination? = (!isSearching
            && ((model.totalSongs ?? model.tracks.count) > 8))
            ? .lxArtistAllSongs(source: source, artistID: model.pagingArtistID,
                                tracks: model.tracks,
                                totalCount: model.totalSongs,
                                backgroundURL: resolvedImageURL)
            : nil
        return VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            ArtistSectionTitle(
                title: "歌曲排行",
                destination: allSongsDestination
            )
            .padding(.horizontal, Theme.Spacing.page)

            LazyVStack(spacing: Theme.Spacing.none) {
                // #137 C4：行身份与高亮按出现序，与
                // 网易歌手页同口径。
                let rowIDs = occurrenceRowIDs(for: tracks)
                let rowOrdinals = occurrenceOrdinals(for: tracks)
                let currentOrdinal = currentOccurrenceOrdinal(
                    queue: isSearching ? model.searchCorpus : model.tracks)
                let currentKey = player.currentTrack?.playbackKey
                ForEach(Array(rowIDs.enumerated()), id: \.element) { pair in
                    let index = pair.offset
                    let track = tracks[index]
                    let rowKey = track.playbackKey
                    let rowOrdinal = rowOrdinals[index]
                    let isCurrent = rowKey == currentKey
                        && rowOrdinal == currentOrdinal
                    TrackRow(
                        track: track, playbackKey: rowKey, index: index + 1, style: .artist,
                        isCurrent: isCurrent,
                        isPlayingCurrent: isCurrent && player.isPlaying && !player.showNowPlaying,
                        servedQuality: isCurrent ? player.servedQuality : nil,
                        isLocallyFavorite: favorites.contains(key: rowKey),
                        isCloudFavorite: cloudFavorites.displayContains(playbackKey: rowKey, track: track),
                        onToggleFavorite: { toggleTrackFavoriteWithToast(track) }
                    ) {
                        // 队列恒为歌手完整曲目列表（搜索态
                        // 为全量语料，build131）：页内搜索
                        // 只是视图过滤，点中过滤行按出现
                        // 次序映射回队列的对应位置。
                        let queue = isSearching ? model.searchCorpus : model.tracks
                        player.play(tracks: queue,
                                    source: .none,
                                    startAtIndex: queueOccurrenceIndex(
                                        queue: queue, key: track.playbackKey,
                                        ordinal: rowOrdinal))
                    }
                    .equatable()
                    if index < tracks.count - 1 {
                        Divider()
                            .padding(.leading, 86)
                            .padding(.trailing, Theme.Spacing.page)
                    }
                }
            }
            .padding(.horizontal, Theme.Spacing.sm)

            if let allSongsDestination {
                // 预览下方「全部 N 首歌曲」入口（build126）：
                // N 为官方总量；官方总量未到时按已加载数
                // 呈现并在全量页继续分页拉取。
                NavigationLink(value: allSongsDestination) {
                    // build128：居中磨砂条，点按行为不变。
                    DetailAllCountBar(text: model.totalSongs.map { "全部 \($0) 首歌曲" }
                        ?? "全部歌曲")
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.md)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - LX album shelf card & full albums grid (build128)

/// LX 专辑横滑卡（build128 从 albumShelf 内联抽出，
/// 完整专辑页网格共用同一卡面与长按菜单）。
struct LXAlbumShelfCard: View {
    let album: LXCatalogService.LXArtistAlbum
    let source: LXCatalogPlatform
    let artistName: String
    var artistID: String? = nil

    /// 官方真实曲目总数（build128）：卡面先出，数字
    /// 解析到再填；解析失败不显示（album.songCount
    /// 是列表字段/派生下限，不作显示口径）。
    @State private var resolvedCount: Int?

    var body: some View {
        NavigationLink(value: Destination.lxAlbum(
            source: source, id: album.id, name: album.name,
            artistName: album.artistName.isEmpty ? artistName : album.artistName,
            coverURL: album.coverURL)) {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                CachedAsyncImage(url: album.coverURL?.resizedImageURL(384)) {
                    RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                        .fill(.quaternary.opacity(0.35))
                }
                .frame(width: 140, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                Text(album.name)
                    .font(AppFont.font(size: 13, weight: .medium))
                    .lineLimit(1)
                if let count = resolvedCount {
                    Text("\(count) 首")
                        .font(AppFont.font(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 140)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: album.id) {
            resolvedCount = await LXCatalogService.albumSongCount(
                source: source, albumID: album.id)
        }
        .collectionContextMenu(.lxAlbum(
            source: source, id: album.id, name: album.name,
            artistName: album.artistName.isEmpty ? artistName : album.artistName,
            coverURL: album.coverURL,
            artistDestination: .lxArtist(
                source: source, name: artistName,
                avatarURL: nil, artistID: artistID)))
    }
}

/// LX 完整专辑页（build128）：与网易云完整专辑页同
/// 形态（沉浸背景 + 网格 + 计数行），分页按原始行数
/// 推进、官方总量耗尽口径同 build127；派生兜底时
/// pageLoader 为 nil、静态呈现种子全量。
struct LXArtistAlbumGridView: View {
    @State private var immersiveIsLight = false
    let title: String
    let albums: [LXCatalogService.LXArtistAlbum]
    let source: LXCatalogPlatform
    let artistName: String
    var artistID: String? = nil
    var backgroundURL: URL?
    var totalCount: Int? = nil
    var seedRawOffset: Int = 0
    var pageLoader: ((Int) async -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?, exhausted: Bool, rawCount: Int))? = nil

    @State private var allAlbums: [LXCatalogService.LXArtistAlbum] = []
    @State private var loadedTotal: Int?
    @State private var isLoadingMore = false
    @State private var exhausted = false
    @State private var didSeed = false
    @State private var nextOffset = 0

    private let columns = [GridItem(.adaptive(minimum: 140), spacing: Theme.Spacing.page)]

    private var displayAlbums: [LXCatalogService.LXArtistAlbum] { didSeed ? allAlbums : albums }
    private var displayTotal: Int? { loadedTotal ?? totalCount }

    init(
        title: String,
        albums: [LXCatalogService.LXArtistAlbum],
        source: LXCatalogPlatform,
        artistName: String,
        artistID: String? = nil,
        backgroundURL: URL? = nil,
        totalCount: Int? = nil,
        seedRawOffset: Int = 0,
        pageLoader: ((Int) async -> (albums: [LXCatalogService.LXArtistAlbum], total: Int?, exhausted: Bool, rawCount: Int))? = nil
    ) {
        self.title = title
        self.albums = albums
        self.source = source
        self.artistName = artistName
        self.artistID = artistID
        self.backgroundURL = backgroundURL
        self.totalCount = totalCount
        self.seedRawOffset = seedRawOffset
        self.pageLoader = pageLoader
    }

    var body: some View {
        ZStack {
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.none) {
                    HStack {
                        Text(verbatim: exhausted
                             ? "共 \(displayAlbums.count) 张"
                             : (displayTotal.map { "共 \($0) 张" }
                                ?? "已加载 \(displayAlbums.count) 张"))
                            .font(AppFont.font(.subheadline))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.top, Theme.Spacing.xl)
                    .padding(.bottom, Theme.Spacing.xs)

                    LazyVGrid(columns: columns, spacing: Theme.Spacing.section) {
                        ForEach(displayAlbums) { album in
                            LXAlbumShelfCard(album: album, source: source,
                                             artistName: artistName,
                                             artistID: artistID)
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.page)
                    .padding(.top, Theme.Spacing.md)
                    .frame(maxWidth: .infinity)

                    if pageLoader != nil {
                        loadMoreSentinel
                    }
                    PlayerClearanceSpacer()
                }
            }
            .scrollBounceBehavior(.always)
            .background { ArtistFusedBackground(imageURL: backgroundURL, isLight: $immersiveIsLight) }
        }
        .environment(\.colorScheme, immersiveIsLight ? .light : .dark)
        .environment(\.detailInk, immersiveIsLight ? .black : .white)
        .publishDetailBackdrop(isLight: immersiveIsLight)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            guard !didSeed else { return }
            allAlbums = albums
            loadedTotal = totalCount
            nextOffset = seedRawOffset
            didSeed = true
            if pageLoader == nil {
                exhausted = true
            } else if let totalCount, albums.count >= totalCount {
                exhausted = true
            }
            if pageLoader != nil, allAlbums.isEmpty, !exhausted {
                await loadMore()
            }
        }
    }

    @ViewBuilder
    private var loadMoreSentinel: some View {
        if isLoadingMore {
            HStack(spacing: Theme.Spacing.md) {
                ProgressView()
                Text("正在加载更多专辑…")
                    .font(AppFont.font(.footnote))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.page)
        } else if displayAlbums.isEmpty, exhausted {
            VStack(spacing: Theme.Spacing.lg) {
                Text("专辑加载失败")
                    .font(AppFont.font(.subheadline))
                    .foregroundStyle(.secondary)
                Button("重新加载") {
                    exhausted = false
                    nextOffset = 0
                    Task { await loadMore() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Spacing.wide)
        } else if !exhausted {
            Color.clear
                .frame(height: 1)
                .onAppear { Task { await loadMore() } }
        }
    }

    private func loadMore() async {
        guard let pageLoader, !isLoadingMore, !exhausted else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let page = await pageLoader(nextOffset)
        nextOffset += page.rawCount > 0 ? page.rawCount : page.albums.count
        if let total = page.total { loadedTotal = total }
        var seen = Set(allAlbums.map(\.id))
        let fresh = page.albums.filter { seen.insert($0.id).inserted }
        allAlbums.append(contentsOf: fresh)
        if page.exhausted || page.rawCount == 0 {
            exhausted = true
        }
    }
}

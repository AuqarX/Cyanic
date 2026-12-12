import Foundation

/// Thin field mapping from the ported MeloX models to Echo's view models.
/// This layer only converts values; every request goes through
/// `MeloXNeteaseDirectClient` with MeloX endpoints and parameters.
enum MeloXNeteaseAdapter {

    // MARK: - Tracks

    static func track(from song: MeloXSong) -> Track {
        Track(
            id: song.id,
            name: song.name,
            artists: song.artists.map { artist in
                ArtistRef(
                    id: artist.id,
                    name: artist.name,
                    picUrl: artist.avatarURL ?? artist.picURL
                )
            },
            album: albumRef(from: song.album),
            durationMS: song.durationMS,
            alias: song.aliases,
            transNames: song.transNames,
            fee: song.fee ?? 0,
            mvID: song.musicVideoID ?? 0,
            trackNo: song.trackNumber ?? 0,
            disc: song.disc,
            noCopyright: song.noCopyright,
            isCloud: song.isCloud,
            embeddedPrivilege: song.embeddedPrivilege.map(trackPrivilege(from:)),
            audioAvailability: audioAvailability(from: song.audioAvailability)
        )
    }

    static func tracks(from songs: [MeloXSong]) -> [Track] {
        songs.map(track(from:))
    }

    private static func albumRef(from album: MeloXAlbum?) -> AlbumRef {
        guard let album else {
            return AlbumRef(id: 0, name: "", picUrl: nil)
        }
        return AlbumRef(
            id: album.id,
            name: album.name,
            picUrl: album.picURL ?? neteaseArtworkURLString(picID: album.picID)
        )
    }

    static func trackPrivilege(from privilege: MeloXTrackPrivilege) -> TrackPrivilege {
        TrackPrivilege(
            id: privilege.id,
            fee: privilege.fee,
            pl: privilege.pl,
            st: privilege.st,
            cs: privilege.cs,
            maxbr: privilege.maxbr,
            payed: privilege.payed,
            subp: privilege.subp,
            fl: privilege.fl
        )
    }

    static func trackPrivileges(
        from privileges: [MeloXTrackPrivilege]?
    ) -> [TrackPrivilege]? {
        guard let privileges else { return nil }
        return privileges.filter { $0.id > 0 }.map(trackPrivilege(from:))
    }

    static func audioAvailability(
        from availability: MeloXSongAudioAvailability
    ) -> TrackAudioAvailability {
        TrackAudioAvailability(
            standard: availability.standard.map(audioResource(from:)),
            medium: availability.medium.map(audioResource(from:)),
            high: availability.high.map(audioResource(from:)),
            lossless: availability.lossless.map(audioResource(from:)),
            hiResolution: availability.hiResolution.map(audioResource(from:)),
            highDefinitionSurround: availability.highDefinitionSurround.map(audioResource(from:)),
            immersiveSurround: availability.immersiveSurround.map(audioResource(from:)),
            ultraClearMaster: availability.ultraClearMaster.map(audioResource(from:)),
            isKnown: availability.isKnown
        )
    }

    private static func audioResource(
        from resource: MeloXSongAudioResource
    ) -> TrackAudioResource {
        TrackAudioResource(
            br: resource.bitrate,
            fid: resource.fileID,
            size: resource.size,
            vd: resource.volumeDelta,
            sr: resource.sampleRate
        )
    }

    // MARK: - Playlists

    static func playlistSummary(from playlist: MeloXPlaylist) -> PlaylistSummary {
        PlaylistSummary(
            id: playlist.id,
            name: playlist.name,
            coverURL: playlist.coverURLString,
            playCount: playlist.playCount,
            trackCount: playlist.trackCount,
            copywriter: playlist.copywriter,
            creator: playlist.creator.map(playlistCreator(from:)),
            specialType: playlist.specialType,
            privacy: playlist.privacy,
            subscribed: playlist.subscribed,
            updateTime: playlist.updateTime
        )
    }

    static func playlistSummaries(from playlists: [MeloXPlaylist]) -> [PlaylistSummary] {
        // id 0 is the lenient decoder's missing-id placeholder; such an
        // entry cannot be opened, so drop it instead of showing a dead card.
        playlists.filter { $0.id > 0 }.map(playlistSummary(from:))
    }

    static func playlistDetail(from playlist: MeloXPlaylist) -> PlaylistDetail {
        PlaylistDetail(
            id: playlist.id,
            name: playlist.name,
            coverImgUrl: playlist.coverURLString,
            creator: playlist.creator.map(playlistCreator(from:)),
            description: playlist.playlistDescription,
            trackCount: playlist.trackCount,
            playCount: playlist.playCount,
            subscribedCount: playlist.subscribedCount,
            subscribed: playlist.subscribed,
            trackIds: playlist.trackIDs.map { TrackIDRef(id: $0.id) },
            tracks: tracks(from: playlist.tracks),
            specialType: playlist.specialType,
            updateTime: playlist.updateTime
        )
    }

    private static func playlistCreator(from creator: MeloXUserSummary) -> PlaylistCreator {
        PlaylistCreator(
            userId: creator.userID,
            nickname: creator.nickname,
            avatarUrl: creator.avatarURLString
        )
    }

    static func toplistItem(from entry: MeloXToplistEntry) -> ToplistItem {
        ToplistItem(
            id: entry.playlist.id,
            name: entry.playlist.name,
            coverImgUrl: entry.playlist.coverURLString,
            updateFrequency: entry.playlist.updateFrequency,
            tracks: entry.previewTracks.map {
                ToplistTrackPreview(first: $0.first, second: $0.second)
            },
            playCount: entry.playlist.playCount
        )
    }

    // MARK: - Albums and artists

    static func albumSummary(from album: MeloXAlbum) -> AlbumSummary {
        AlbumSummary(
            id: album.id,
            name: album.name,
            picUrl: album.picURL ?? neteaseArtworkURLString(picID: album.picID),
            artistName: album.artists.map(\.name).joined(separator: " / "),
            publishTime: Int(album.publishTime ?? 0),
            size: album.size ?? 0,
            subType: album.subType,
            alias: album.aliases
        )
    }

    static func albumDetail(from album: MeloXAlbum) -> AlbumDetail {
        AlbumDetail(
            id: album.id,
            name: album.name,
            picUrl: album.picURL ?? neteaseArtworkURLString(picID: album.picID),
            artist: album.artists.first.map(artistSummary(from:)),
            publishTime: Int(album.publishTime ?? 0),
            description: album.albumDescription,
            company: album.company,
            size: album.size ?? 0,
            subType: album.subType
        )
    }

    static func artistSummary(from artist: MeloXArtist) -> ArtistSummary {
        ArtistSummary(
            id: artist.id,
            name: artist.name,
            picUrl: artist.avatarURL ?? artist.picURL,
            albumSize: artist.albumSize ?? 0,
            musicSize: artist.musicSize ?? 0,
            briefDesc: artist.briefDesc,
            alias: artist.aliases,
            followed: artist.isFollowed
        )
    }

    // MARK: - Account

    static func userProfile(
        from profile: MeloXAccountProfile,
        level: Int = 0,
        listenSongs: Int = 0
    ) -> UserProfile {
        UserProfile(
            userId: profile.id,
            nickname: profile.nickname,
            avatarUrl: profile.avatarURLString,
            backgroundUrl: profile.backgroundURLString,
            signature: profile.signature,
            vipType: profile.vipType ?? 0,
            level: max(profile.level ?? 0, level),
            follows: profile.follows ?? 0,
            followeds: profile.followeds ?? 0,
            listenSongs: max(profile.listenSongs ?? 0, listenSongs),
            playlistBeSubscribedCount: profile.playlistBeSubscribedCount ?? 0
        )
    }

    static func userProfile(from user: MeloXSocialUser) -> UserProfile {
        UserProfile(
            userId: user.id,
            nickname: user.nickname,
            avatarUrl: user.avatarURLString,
            backgroundUrl: user.backgroundURLString,
            signature: user.signature,
            vipType: user.vipType ?? 0,
            level: 0,
            follows: user.follows ?? 0,
            followeds: user.followeds ?? 0,
            listenSongs: 0,
            playlistBeSubscribedCount: 0
        )
    }

    // MARK: - Playback

    static func songURLData(from source: MeloXSongURL) -> SongURLData {
        SongURLData(
            id: source.id,
            url: source.url,
            br: source.bitrate ?? 0,
            size: source.size ?? 0,
            type: source.format,
            level: source.level,
            fee: source.fee ?? 0,
            freeTrialInfo: source.freeTrialInfo.map {
                FreeTrialInfo(start: $0.start, end: $0.end)
            },
            time: source.time ?? 0,
            payed: source.payed
        )
    }

    // MARK: - Lyrics

    static func lyricResponse(from response: MeloXLyricResponse) -> LyricResponse {
        LyricResponse(
            lrc: response.lrc.map { LyricResponse.LyricBody(lyric: $0.lyric) },
            tlyric: response.tlyric.map { LyricResponse.LyricBody(lyric: $0.lyric) },
            romalrc: response.romalrc.map { LyricResponse.LyricBody(lyric: $0.lyric) },
            yrc: response.yrc.map { LyricResponse.LyricBody(lyric: $0.lyric) },
            ytlrc: response.ytlrc.map { LyricResponse.LyricBody(lyric: $0.lyric) },
            yromalrc: response.yromalrc.map { LyricResponse.LyricBody(lyric: $0.lyric) },
            lyricUser: response.lyricUser.map { LyricContributor(nickname: $0.nickname) },
            transUser: response.transUser.map { LyricContributor(nickname: $0.nickname) },
            nolyric: response.nolyric,
            uncollected: response.uncollected,
            pureMusic: response.pureMusic
        )
    }

    // MARK: - Comments

    static func commentItem(from comment: MeloXSongComment) -> NeteaseAPI.CommentItem {
        NeteaseAPI.CommentItem(
            id: Int(clamping: comment.id),
            content: comment.content,
            likedCount: comment.likedCount,
            user: comment.user.map { NeteaseAPI.CommentUser(nickname: $0.nickname) },
            time: comment.time.map { Int64($0) }
        )
    }

    static func commentResponse(
        from response: MeloXSongCommentsResponse
    ) -> NeteaseAPI.CommentResponse {
        func unique(_ values: [NeteaseAPI.CommentItem]) -> [NeteaseAPI.CommentItem] {
            var seen = Set<Int>()
            return values.filter { seen.insert($0.id).inserted }
        }
        return NeteaseAPI.CommentResponse(
            comments: unique(response.comments.map(commentItem(from:))),
            hotComments: unique(response.hotComments.map(commentItem(from:))),
            topComments: unique(response.topComments.map(commentItem(from:))),
            total: response.total
        )
    }

    // MARK: - Library

    static func playRecordItem(from record: MeloXUserPlayRecord) -> PlayRecordItem {
        PlayRecordItem(
            playCount: record.playCount,
            score: record.score ?? 0,
            song: track(from: record.song)
        )
    }

    static func cloudSongItem(from song: MeloXCloudSong) -> CloudSongItem {
        CloudSongItem(
            songId: song.songID,
            songName: song.songName,
            artist: song.artist,
            fileSize: Int(clamping: song.fileSize),
            simpleSong: song.simpleSong.map(track(from:))
        )
    }

    static func searchResult(from payload: MeloXSearchPayload?) -> NeteaseAPI.SearchResult {
        guard let payload else {
            return NeteaseAPI.SearchResult(
                songs: nil, albums: nil, artists: nil, playlists: nil,
                songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil
            )
        }
        return NeteaseAPI.SearchResult(
            songs: payload.songs.map(tracks(from:)),
            albums: payload.albums.map { $0.map(albumSummary(from:)) },
            artists: payload.artists.map { $0.map(artistSummary(from:)) },
            playlists: payload.playlists.map(playlistSummaries(from:)),
            songCount: payload.songCount,
            albumCount: payload.albumCount,
            artistCount: payload.artistCount,
            playlistCount: payload.playlistCount
        )
    }
}

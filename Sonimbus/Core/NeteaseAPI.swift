import Foundation

enum NeteaseAPI {
    private static var client: NeteaseClient { .shared }

    private static func weapi<T: Decodable>(
        _ type: T.Type,
        _ path: String,
        _ payload: [String: Any] = [:]
    ) async throws -> T {
        let data = try await client.weapi(path, payload)
        return try client.decoded(type, from: data)
    }

    private static func eapi<T: Decodable>(
        _ type: T.Type,
        _ path: String,
        _ payload: [String: Any] = [:],
        desktopIdentity: Bool = false
    ) async throws -> T {
        let data = try await client.eapi(path, payload, desktopIdentity: desktopIdentity)
        return try client.decoded(type, from: data)
    }

    struct CodeOnly: Decodable { let code: Int }

    // MARK: Authentication

    private struct QRKeyResponse: Decodable {
        let unikey: String
    }

    struct QRCheckResponse: Decodable {
        let code: Int
        let message: String?
        let nickname: String?
        let avatarUrl: String?
    }

    static func qrKey(client: NeteaseClient = .shared) async throws -> String {
        let data = try await client.weapi("/login/qrcode/unikey", ["type": 1])
        return try client.decoded(QRKeyResponse.self, from: data).unikey
    }

    static func qrLoginURL(key: String) -> String {
        "https://music.163.com/login?codekey=\(key)"
    }

    static func qrCheck(key: String, client: NeteaseClient = .shared) async throws -> QRCheckResponse {
        let data = try await client.weapi("/login/qrcode/client/login", ["key": key, "type": 1])
        return try JSONDecoder().decode(QRCheckResponse.self, from: data)
    }

    static func logout(detachedCookies: [String: String]? = nil) async {
        let cookies = detachedCookies ?? client.authenticationCookies()
        guard !cookies.isEmpty else { return }
        let detached = NeteaseClient(persistsAuthentication: false, configuration: .ephemeral)
        detached.replaceAuthentication(with: cookies)
        _ = try? await detached.weapi("/logout", requestTimeout: 2, absorbResponseCookies: false)
    }

    enum CookieLoginError: LocalizedError, Equatable {
        case invalidHeader
        case validationFailed

        var errorDescription: String? {
            switch self {
            case .invalidHeader:
                "请输入包含有效 MUSIC_U 的 Cookie（可同时包含 __csrf）"
            case .validationFailed:
                "Cookie 登录验证失败，请检查 Cookie 是否过期或格式是否正确"
            }
        }
    }

    /// Parses a browser `Cookie` header into authentication cookies (`MUSIC_U`, optional `__csrf`).
    static func parseCookieLoginHeader(_ header: String) throws -> [String: String] {
        var parsed: [String: String] = [:]
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard name == "MUSIC_U" || name == "__csrf" else { continue }
            guard pair.count == 2, parsed[name] == nil else {
                throw CookieLoginError.invalidHeader
            }
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.allSatisfy({
                $0 >= 0x21 && $0 <= 0x7E && $0 != 0x22 && $0 != 0x2C && $0 != 0x5C
            }) else {
                throw CookieLoginError.invalidHeader
            }
            parsed[name] = value
        }
        guard parsed["MUSIC_U"] != nil else { throw CookieLoginError.invalidHeader }
        return parsed
    }

    /// Validates a browser Cookie in an isolated client before replacing the active session.
    static func loginWithCookie(
        _ header: String,
        using candidate: NeteaseClient = NeteaseClient(persistsAuthentication: false, configuration: .ephemeral)
    ) async throws -> NeteaseClient {
        let cookies = try parseCookieLoginHeader(header)
        try Task.checkCancellation()
        candidate.replaceAuthentication(with: cookies)
        do {
            guard let profile = try await account(client: candidate),
                  profile.userId > 0,
                  candidate.isLoggedIn else {
                throw CookieLoginError.validationFailed
            }
            try Task.checkCancellation()
            return candidate
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CookieLoginError {
            throw error
        } catch {
            throw CookieLoginError.validationFailed
        }
    }

    static func refreshLogin() async throws {
        _ = try await client.weapi("/login/token/refresh")
    }

    private struct AccountResponse: Decodable {
        let profile: UserProfile?
    }

    static func account(client: NeteaseClient = .shared) async throws -> UserProfile? {
        let data = try await client.weapi("/w/nuser/account/get")
        return try client.decoded(AccountResponse.self, from: data).profile
    }

    private struct VIPInfoResponse: Decodable {
        let data: VIPMembership?
    }

    static func vipInfo(userID: Int) async throws -> VIPMembership? {
        try await weapi(
            VIPInfoResponse.self,
            "/music-vip-membership/front/vip/info",
            ["userId": userID]
        ).data
    }

    // MARK: Home and discovery

    private struct PersonalizedResponse: Decodable {
        let result: [PlaylistSummary]
    }

    static func personalizedPlaylists(limit: Int = 24) async throws -> [PlaylistSummary] {
        try await weapi(
            PersonalizedResponse.self,
            "/personalized/playlist",
            ["limit": limit, "total": true, "n": 1_000]
        ).result
    }

    private struct RecommendResourceResponse: Decodable {
        let recommend: [PlaylistSummary]
    }

    static func recommendedPlaylists() async throws -> [PlaylistSummary] {
        try await weapi(RecommendResourceResponse.self, "/v1/discovery/recommend/resource").recommend
    }

    private struct RecommendSongsResponse: Decodable {
        struct Body: Decodable { let dailySongs: [Track]? }
        let data: Body?
    }

    static func dailySongs() async throws -> [Track] {
        try await weapi(RecommendSongsResponse.self, "/v3/discovery/recommend/songs")
            .data?.dailySongs ?? []
    }

    private struct RecommendDislikeResponse: Decodable {
        let data: Track

        private enum CodingKeys: String, CodingKey { case data }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let track = try container.decode(Track.self, forKey: .data)
            guard track.id > 0,
                  !track.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .data,
                    in: container,
                    debugDescription: "Replacement track is incomplete"
                )
            }
            data = track
        }
    }

    static func dislikeRecommendedSong(id: Int) async throws -> Track {
        try await eapi(
            RecommendDislikeResponse.self,
            "/v2/discovery/recommend/dislike",
            ["resId": id, "resType": 4, "sceneType": 1],
            desktopIdentity: true
        ).data
    }

    static func addToMusicBlacklist(_ target: MusicBlacklistTarget) async throws {
        guard client.isLoggedIn else { throw NeteaseAPIError.needLogin }
        guard target.contentID > 0 else {
            throw NeteaseAPIError.business(code: 400, message: "无法识别这项音乐内容")
        }
        _ = try await eapi(
            CodeOnly.self,
            "/music-blacklist/add",
            ["contentType": target.contentType, "contentIdList": [String(target.contentID)]],
            desktopIdentity: true
        )
    }

    static func songCommentThread(songID: Int) -> String { "R_SO_4_\(songID)" }

    static func songComments(songID: Int, limit: Int = 20, offset: Int = 0) async throws -> SongCommentsPage {
        guard songID > 0 else {
            throw NeteaseAPIError.business(code: 400, message: "无法识别这首歌曲")
        }
        return try await eapi(
            SongCommentsPage.self,
            "/v1/resource/comments/\(songCommentThread(songID: songID))",
            ["limit": limit, "offset": offset]
        )
    }

    static func likeComment(songID: Int, commentID: Int, like: Bool) async throws {
        guard client.isLoggedIn else { throw NeteaseAPIError.needLogin }
        guard songID > 0, commentID > 0 else {
            throw NeteaseAPIError.business(code: 400, message: "无法识别这条评论")
        }
        _ = try await eapi(
            CodeOnly.self,
            like ? "/v1/comment/like" : "/v1/comment/unlike",
            ["threadId": songCommentThread(songID: songID), "commentId": String(commentID)],
            desktopIdentity: true
        )
    }

    private struct NewSongResponse: Decodable {
        struct Item: Decodable { let song: Track? }
        let result: [Item]
    }

    static func newSongs(limit: Int = 16) async throws -> [Track] {
        try await weapi(
            NewSongResponse.self,
            "/personalized/newsong",
            ["type": "recommend", "limit": limit, "areaId": 0]
        ).result.compactMap(\.song)
    }

    struct TopPlaylistResponse: Decodable {
        let playlists: [PlaylistSummary]
        let more: Bool?
    }

    static func topPlaylists(
        category: String = "全部",
        order: String = "hot",
        limit: Int = 30,
        offset: Int = 0
    ) async throws -> TopPlaylistResponse {
        try await weapi(
            TopPlaylistResponse.self,
            "/playlist/list",
            ["cat": category, "order": order, "limit": limit, "offset": offset, "total": true]
        )
    }

    struct PlaylistCategory: Decodable, Hashable, Identifiable {
        let name: String
        let category: Int
        var id: String { name }
    }

    private struct PlaylistCatalogueResponse: Decodable {
        let sub: [PlaylistCategory]
    }

    static func playlistCategories() async throws -> [PlaylistCategory] {
        try await weapi(PlaylistCatalogueResponse.self, "/playlist/catalogue").sub
    }

    private struct ToplistResponse: Decodable { let list: [ToplistItem] }

    static func toplists() async throws -> [ToplistItem] {
        try await eapi(ToplistResponse.self, "/toplist").list
    }

    private struct NewAlbumsResponse: Decodable { let albums: [AlbumSummary] }

    static func newAlbums(limit: Int = 24) async throws -> [AlbumSummary] {
        try await weapi(
            NewAlbumsResponse.self,
            "/album/new",
            ["area": "ALL", "limit": limit, "offset": 0, "total": true]
        ).albums
    }

    private struct TopArtistsResponse: Decodable {
        struct Body: Decodable { let artists: [ArtistSummary] }
        let list: Body
    }

    static func topArtists(limit: Int = 24) async throws -> [ArtistSummary] {
        try await weapi(
            TopArtistsResponse.self,
            "/toplist/artist",
            ["type": 1, "limit": limit, "offset": 0, "total": true]
        ).list.artists
    }

    private struct PersonalizedMVResponse: Decodable { let result: [MVSummary]? }

    static func personalizedMVs(limit: Int = 12) async throws -> [MVSummary] {
        let result = try await weapi(PersonalizedMVResponse.self, "/personalized/mv").result ?? []
        return Array(result.prefix(max(0, limit)))
    }

    private struct LatestMVResponse: Decodable {
        let data: [MVSummary]?
        let hasMore: Bool?
    }

    static func latestMVs(area: String = "", limit: Int = 24) async throws -> [MVSummary] {
        try await weapi(
            LatestMVResponse.self,
            "/mv/first",
            ["area": area, "limit": limit, "total": true]
        ).data ?? []
    }

    struct PlaylistCreateResponse: Decodable {
        let code: Int
        let id: Int?
    }

    @discardableResult
    static func createPlaylist(name: String, isPrivate: Bool) async throws -> Int? {
        try await weapi(
            PlaylistCreateResponse.self,
            "/playlist/create",
            ["name": name, "privacy": isPrivate ? 10 : 0, "type": "NORMAL"]
        ).id
    }

    static func deletePlaylist(id: Int) async throws {
        _ = try await weapi(CodeOnly.self, "/playlist/remove", ["ids": "[\(id)]"])
    }

    static func updatePlaylistName(id: Int, name: String) async throws {
        _ = try await weapi(CodeOnly.self, "/playlist/update/name", ["id": id, "name": name])
    }

    static func updatePlaylistDescription(id: Int, description: String) async throws {
        _ = try await weapi(CodeOnly.self, "/playlist/desc/update", ["id": id, "desc": description])
    }

    static func updatePlaylistCover(id: Int, imageID: String) async throws {
        _ = try await weapi(
            CodeOnly.self,
            "/playlist/cover/update",
            ["id": id, "coverImgId": imageID]
        )
    }

    static func playlistTracks(operation: String, playlistID: Int, trackIDs: [Int]) async throws {
        guard !trackIDs.isEmpty else { return }
        let ids = "[" + trackIDs.map(String.init).joined(separator: ",") + "]"
        let payload: [String: Any] = [
            "op": operation,
            "pid": playlistID,
            "trackIds": ids,
            "imme": "true",
        ]
        let data = try await client.weapi("/playlist/manipulate/tracks", payload)

        if operation == "add",
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           object["code"] as? Int == 512 {
            let doubled = "[" + (trackIDs + trackIDs).map(String.init).joined(separator: ",") + "]"
            let retry = try await client.weapi(
                "/playlist/manipulate/tracks",
                ["op": operation, "pid": playlistID, "trackIds": doubled, "imme": "true"]
            )
            _ = try client.decoded(CodeOnly.self, from: retry)
            return
        }

        _ = try client.decoded(CodeOnly.self, from: data)
    }

    // MARK: Details

    struct PlaylistDetailResponse: Decodable {
        let playlist: PlaylistDetail
        let privileges: [TrackPrivilege]?
    }

    static func playlist(id: Int) async throws -> PlaylistDetailResponse {
        let response = try await weapi(
            PlaylistDetailResponse.self,
            "/v6/playlist/detail",
            ["id": id, "n": 100_000, "s": 8]
        )
        var tracks = response.playlist.tracks
        var privileges = response.privileges ?? []
        let known = Set(response.playlist.tracks.map(\.id))
        var missingIDs = Set<Int>()
        let missing = response.playlist.trackIds
            .map(\.id)
            .filter { !known.contains($0) && missingIDs.insert($0).inserted }
        if !missing.isEmpty {
            do {
                let fetched = try await songDetails(ids: missing)
                tracks.append(contentsOf: fetched.songs)
                privileges.append(contentsOf: fetched.privileges ?? [])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep tracks already returned by /v6/playlist/detail when a
                // supplementary detail chunk fails transiently.
            }
        }
        try Task.checkCancellation()
        let order = response.playlist.trackIds.enumerated().reduce(into: [Int: Int]()) { result, item in
            if result[item.element.id] == nil { result[item.element.id] = item.offset }
        }
        let privilegeByID = Dictionary(privileges.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let combined = tracks
            .map { $0.applyingPrivilege(privilegeByID[$0.id]) }
            .sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        let detail = PlaylistDetail(
            id: response.playlist.id,
            name: response.playlist.name,
            coverImgUrl: response.playlist.coverImgUrl,
            description: response.playlist.description,
            trackCount: response.playlist.trackCount,
            playCount: response.playlist.playCount,
            subscribedCount: response.playlist.subscribedCount,
            creator: response.playlist.creator,
            tracks: combined,
            trackIds: response.playlist.trackIds
        )
        return PlaylistDetailResponse(playlist: detail, privileges: privileges)
    }

    struct SongDetailResponse: Decodable {
        let songs: [Track]
        let privileges: [TrackPrivilege]?
    }

    static func songDetails(ids: [Int]) async throws -> SongDetailResponse {
        guard !ids.isEmpty else { return SongDetailResponse(songs: [], privileges: []) }
        var songs: [Track] = []
        var privileges: [TrackPrivilege] = []
        for chunk in ids.chunked(size: 500) {
            try Task.checkCancellation()
            let objects = "[" + chunk.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
            let response = try await eapi(SongDetailResponse.self, "/v3/song/detail", ["c": objects], desktopIdentity: true)
            songs.append(contentsOf: response.songs)
            privileges.append(contentsOf: response.privileges ?? [])
        }
        return SongDetailResponse(songs: songs, privileges: privileges)
    }

    static func album(id: Int) async throws -> AlbumDetailResponse {
        try await weapi(AlbumDetailResponse.self, "/v1/album/\(id)")
    }

    struct ArtistResponse: Decodable {
        let artist: ArtistSummary
        let hotSongs: [Track]
    }

    struct ArtistAlbumsResponse: Decodable {
        let artist: ArtistSummary?
        let hotAlbums: [AlbumSummary]
        let more: Bool?
    }

    struct ArtistSongsResponse: Decodable {
        let songs: [Track]
        let hasMore: Bool

        private enum CodingKeys: String, CodingKey {
            case songs, more
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            songs = (try? container.decode([Track].self, forKey: .songs)) ?? []
            if let value = try? container.decode(Bool.self, forKey: .more) {
                hasMore = value
            } else {
                hasMore = ((try? container.decode(Int.self, forKey: .more)) ?? 0) != 0
            }
        }
    }

    static func artist(id: Int) async throws -> ArtistResponse {
        try await weapi(ArtistResponse.self, "/v1/artist/\(id)")
    }

    static func artistAlbums(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistAlbumsResponse {
        try await weapi(
            ArtistAlbumsResponse.self,
            "/artist/albums/\(id)",
            ["limit": limit, "offset": offset, "total": true]
        )
    }

    static func artistSongs(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistSongsResponse {
        try await weapi(
            ArtistSongsResponse.self,
            "/v1/artist/songs",
            [
                "id": id,
                "private_cloud": "true",
                "work_type": 1,
                "order": "hot",
                "limit": limit,
                "offset": offset,
            ]
        )
    }

    private struct SimilarArtistsResponse: Decodable { let artists: [ArtistSummary] }

    static func similarArtists(id: Int) async throws -> [ArtistSummary] {
        try await weapi(SimilarArtistsResponse.self, "/discovery/simiArtist", ["artistid": id]).artists
    }

    struct ArtistMVResponse: Decodable {
        let mvs: [MVSummary]
        let hasMore: Bool?
    }

    static func artistMVs(id: Int, limit: Int = 24, offset: Int = 0) async throws -> ArtistMVResponse {
        try await weapi(
            ArtistMVResponse.self,
            "/artist/mvs",
            ["artistId": id, "limit": limit, "offset": offset, "total": true]
        )
    }

    private struct MVDetailResponse: Decodable { let data: MVSummary }

    static func mvDetail(id: Int) async throws -> MVSummary {
        try await weapi(MVDetailResponse.self, "/v1/mv/detail", ["id": id]).data
    }

    // MARK: Playback

    private struct SongURLResponse: Decodable { let data: [SongURLData] }

    static func songURLs(ids: [Int], level: String = "lossless") async throws -> [SongURLData] {
        let ids = "[" + ids.map(String.init).joined(separator: ",") + "]"
        var payload: [String: Any] = ["ids": ids, "level": level, "encodeType": "flac"]
        if level == "sky" { payload["immerseType"] = "c51" }
        return try await eapi(
            SongURLResponse.self,
            "/song/enhance/player/url/v1",
            payload
        ).data
    }

    static func songURLsRetrying(ids: [Int], level: String) async throws -> [SongURLData] {
        try await PlaybackRequestRetry.run { try await songURLs(ids: ids, level: level) }
    }

    struct RecentSongsResponse: Decodable {
        struct Body: Decodable {
            let list: [Entry]
        }
        struct Entry: Decodable {
            let song: Track?
            let playTime: Int64?
            private enum CodingKeys: String, CodingKey { case data, playTime }
            init(from decoder: Decoder) throws {
                let container = try? decoder.container(keyedBy: CodingKeys.self)
                song = try? container?.decode(Track.self, forKey: .data)
                playTime = (try? container?.decode(Int64.self, forKey: .playTime))
                    ?? (try? container?.decode(Int.self, forKey: .playTime)).map(Int64.init)
            }
        }
        let data: Body?

        var records: [PlayRecordItem] {
            var seen = Set<Int>()
            return (data?.list ?? []).compactMap { entry in
                guard let song = entry.song, song.id > 0, seen.insert(song.id).inserted else { return nil }
                return PlayRecordItem(song: song, playTime: entry.playTime)
            }
        }
    }

    static func recentSongs() async throws -> [PlayRecordItem] {
        try await eapi(RecentSongsResponse.self, "/play-record/song/list", ["limit": 300], desktopIdentity: true).records
    }

    static func lyrics(id: Int) async throws -> LyricResponse {
        if let response = try? await eapi(
            LyricResponse.self,
            "/song/lyric/v1",
            ["id": id, "cp": false, "lv": 0, "kv": 0, "tv": 0, "rv": 0,
             "yv": 0, "ytv": 0, "yrv": 0]
        ), LyricsParser.hasUsableLyrics(response) {
            return response
        }
        try Task.checkCancellation()
        return try await eapi(
            LyricResponse.self,
            "/song/lyric",
            ["id": id, "lv": -1, "kv": -1, "tv": -1, "rv": -1]
        )
    }

    private struct MVURLResponse: Decodable { let data: MVURLData }

    static func mvURL(id: Int, resolution: Int = 1_080) async throws -> MVURLData {
        try await weapi(
            MVURLResponse.self,
            "/song/enhance/play/mv/url",
            ["id": id, "r": resolution]
        ).data
    }

    private struct FMResponse: Decodable { let data: [Track]? }

    static func personalFM() async throws -> [Track] {
        try await weapi(FMResponse.self, "/v1/radio/get").data ?? []
    }

    private struct IntelligenceResponse: Decodable {
        struct Item: Decodable {
            let songInfo: Track?
            let id: Int?
        }

        let data: [Item]?
    }

    static func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track] {
        try await weapi(
            IntelligenceResponse.self,
            "/playmode/intelligence/list",
            [
                "songId": songID,
                "type": "fromPlayOne",
                "playlistId": playlistID,
                "startMusicId": songID,
                "count": 1,
            ]
        ).data?.compactMap(\.songInfo) ?? []
    }

    // MARK: Search

    enum SearchType: Int, CaseIterable {
        case songs = 1
        case albums = 10
        case artists = 100
        case playlists = 1_000
        case mvs = 1_004
    }

    struct SearchResult: Decodable {
        let songs: [Track]?
        let albums: [AlbumSummary]?
        let artists: [ArtistSummary]?
        let playlists: [PlaylistSummary]?
        let mvs: [MVSummary]?
        let songCount: Int?
        let albumCount: Int?
        let artistCount: Int?
        let playlistCount: Int?
        let mvCount: Int?
    }

    private struct SearchResponse: Decodable { let result: SearchResult? }

    static func search(
        _ keyword: String,
        type: SearchType,
        limit: Int = 40,
        offset: Int = 0
    ) async throws -> SearchResult {
        let response = try await eapi(
            SearchResponse.self,
            "/cloudsearch/pc",
            ["s": keyword, "type": type.rawValue, "limit": limit, "offset": offset, "total": true]
        )
        return response.result ?? SearchResult(
            songs: nil,
            albums: nil,
            artists: nil,
            playlists: nil,
            mvs: nil,
            songCount: nil,
            albumCount: nil,
            artistCount: nil,
            playlistCount: nil,
            mvCount: nil
        )
    }

    private struct SearchDefaultResponse: Decodable {
        struct Body: Decodable {
            let showKeyword: String?
            let realkeyword: String?
        }

        let data: Body?
    }

    static func searchDefaultKeyword() async throws -> String? {
        let body = try await eapi(SearchDefaultResponse.self, "/search/defaultkeyword/get").data
        return body?.realkeyword ?? body?.showKeyword
    }

    // MARK: Library

    private struct UserPlaylistsResponse: Decodable { let playlist: [PlaylistSummary] }

    static func userPlaylists(userID: Int) async throws -> [PlaylistSummary] {
        try await weapi(
            UserPlaylistsResponse.self,
            "/user/playlist",
            ["uid": userID, "limit": 2_000, "offset": 0, "includeVideo": true]
        ).playlist
    }

    private struct LikedSongsResponse: Decodable { let ids: [Int] }

    static func likedSongIDs(userID: Int) async throws -> [Int] {
        try await weapi(LikedSongsResponse.self, "/song/like/get", ["uid": userID]).ids
    }

    static func likeSong(id: Int, like: Bool) async throws {
        _ = try await eapi(
            CodeOnly.self,
            "/radio/like",
            ["alg": "itembased", "trackId": String(id), "like": like ? "true" : "false", "time": "3"],
            desktopIdentity: true
        )
    }

    private struct SublistResponse<Item: Decodable>: Decodable {
        let data: [Item]
    }

    static func likedAlbums(limit: Int = 500, offset: Int = 0) async throws -> [AlbumSummary] {
        try await weapi(
            SublistResponse<AlbumSummary>.self,
            "/album/sublist",
            ["limit": limit, "offset": offset, "total": true]
        ).data
    }

    static func likedArtists(limit: Int = 500, offset: Int = 0) async throws -> [ArtistSummary] {
        try await weapi(
            SublistResponse<ArtistSummary>.self,
            "/artist/sublist",
            ["limit": limit, "offset": offset, "total": true]
        ).data
    }

    static func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        _ = try await weapi(
            CodeOnly.self,
            "/playlist/\(subscribe ? "subscribe" : "unsubscribe")",
            ["id": id]
        )
    }

    static func subscribeAlbum(id: Int, subscribe: Bool) async throws {
        _ = try await weapi(
            CodeOnly.self,
            "/album/\(subscribe ? "sub" : "unsub")",
            ["id": id]
        )
    }

    static func subscribeArtist(id: Int, subscribe: Bool) async throws {
        // Following an artist through encrypted endpoints can be refused with -460.
        let data = try await client.plainWebAPI(
            "/artist/\(subscribe ? "sub" : "unsub")",
            ["artistId": String(id), "artistIds": "[\(id)]"]
        )
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    private struct PlayRecordResponse: Decodable {
        let weekData: [PlayRecordItem]?
        let allData: [PlayRecordItem]?
    }

    static func playRecords(userID: Int, week: Bool) async throws -> [PlayRecordItem] {
        let response = try await weapi(
            PlayRecordResponse.self,
            "/v1/play/record",
            ["uid": userID, "type": week ? 1 : 0]
        )
        return (week ? response.weekData : response.allData) ?? []
    }

    struct CloudResponse: Decodable {
        let data: [CloudSongItem]?
        let hasMore: Bool?
        let size: Int64?
        let maxSize: Int64?

        init(data: [CloudSongItem]?, hasMore: Bool?, size: Int64?, maxSize: Int64?) {
            self.data = data
            self.hasMore = hasMore
            self.size = size
            self.maxSize = maxSize
        }

        private enum CodingKeys: String, CodingKey {
            case data, hasMore, size, maxSize
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            data = try? container.decode([CloudSongItem].self, forKey: .data)
            hasMore = try? container.decode(Bool.self, forKey: .hasMore)
            size = (try? container.decode(Int64.self, forKey: .size))
                ?? (try? container.decode(String.self, forKey: .size)).flatMap(Int64.init)
            maxSize = (try? container.decode(Int64.self, forKey: .maxSize))
                ?? (try? container.decode(String.self, forKey: .maxSize)).flatMap(Int64.init)
        }
    }

    static func cloudSongs(limit: Int = 1_000, offset: Int = 0) async throws -> CloudResponse {
        try await weapi(
            CloudResponse.self,
            "/v1/cloud/get",
            ["limit": limit, "offset": offset]
        )
    }

    /// Loads every page of the account's Cloud Disk library (beyond the 1,000-song first page).
    static func allCloudSongs(pageSize: Int = 1_000, maxPages: Int = 20) async throws -> CloudResponse {
        var allItems: [CloudSongItem] = []
        var seenIDs = Set<Int>()
        var size: Int64?
        var maxSize: Int64?
        var offset = 0
        var hasMore = true

        for _ in 0..<max(1, maxPages) {
            try Task.checkCancellation()
            let page = try await cloudSongs(limit: pageSize, offset: offset)
            if size == nil { size = page.size }
            if maxSize == nil { maxSize = page.maxSize }
            let batch = page.data ?? []
            let fresh = batch.filter { $0.songId > 0 && seenIDs.insert($0.songId).inserted }
            allItems.append(contentsOf: fresh)
            offset += batch.count
            hasMore = page.hasMore == true && !batch.isEmpty && !fresh.isEmpty
            if !hasMore { break }
        }
        return CloudResponse(data: allItems, hasMore: hasMore, size: size, maxSize: maxSize)
    }

    static func deleteCloudSong(id: Int) async throws {
        _ = try await weapi(CodeOnly.self, "/cloud/del", ["songIds": "[\(id)]"])
    }

    static func matchCloudSong(userID: Int, cloudSongID: Int, targetSongID: Int) async throws {
        _ = try await weapi(
            CodeOnly.self,
            "/cloud/user/song/match",
            ["userId": userID, "songId": cloudSongID, "adjustSongId": targetSongID]
        )
    }

    struct CloudUploadCheck: Decodable {
        let needUpload: Bool
        let songID: String

        private enum CodingKeys: String, CodingKey { case needUpload, songId }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            needUpload = (try? container.decode(Bool.self, forKey: .needUpload)) ?? true
            songID = container.losslessString(forKey: .songId) ?? "0"
        }
    }

    struct UploadToken: Decodable {
        struct Body: Decodable {
            let objectKey: String
            let token: String
            let resourceID: String
            let documentID: String?

            private enum CodingKeys: String, CodingKey {
                case objectKey, token, resourceId, docId
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                objectKey = try container.decode(String.self, forKey: .objectKey)
                token = try container.decode(String.self, forKey: .token)
                resourceID = container.losslessString(forKey: .resourceId) ?? ""
                documentID = container.losslessString(forKey: .docId)
            }
        }

        let result: Body
    }

    struct CloudInfoResponse: Decodable {
        let songID: String

        private enum CodingKeys: String, CodingKey { case songId }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            songID = container.losslessString(forKey: .songId) ?? "0"
        }
    }

    static func checkCloudUpload(md5: String, fileSize: Int64, bitrate: Int) async throws -> CloudUploadCheck {
        try await weapi(
            CloudUploadCheck.self,
            "/cloud/upload/check",
            [
                "bitrate": String(bitrate),
                "ext": "",
                "length": fileSize,
                "md5": md5,
                "songId": "0",
                "version": 1,
            ]
        )
    }

    static func allocateCloudUploadToken(
        md5: String,
        filename: String,
        fileExtension: String
    ) async throws -> UploadToken.Body {
        try await weapi(
            UploadToken.self,
            "/nos/token/alloc",
            [
                "bucket": "jd-musicrep-privatecloud-audio-public",
                "ext": fileExtension,
                "filename": filename,
                "local": false,
                "nos_product": 3,
                "type": "audio",
                "md5": md5,
            ]
        ).result
    }

    static func completeCloudUpload(
        songID: String,
        resourceID: String,
        md5: String,
        filename: String,
        song: String,
        artist: String,
        album: String,
        bitrate: Int
    ) async throws {
        let info = try await weapi(
            CloudInfoResponse.self,
            "/upload/cloud/info/v2",
            [
                "md5": md5,
                "songid": songID,
                "filename": filename,
                "song": song,
                "album": album,
                "artist": artist,
                "bitrate": String(bitrate),
                "resourceId": resourceID,
            ]
        )
        _ = try await weapi(CodeOnly.self, "/cloud/pub/v2", ["songid": info.songID])
    }

    static func allocatePlaylistImageToken(filename: String) async throws -> UploadToken.Body {
        try await weapi(
            UploadToken.self,
            "/nos/token/alloc",
            [
                "bucket": "yyimgs",
                "ext": "jpg",
                "filename": filename,
                "local": false,
                "nos_product": 0,
                "return_body": #"{"code":200,"size":"$(ObjectSize)"}"#,
                "type": "other",
            ]
        ).result
    }

    static func fmTrash(id: Int) async throws {
        _ = try await eapi(
            CodeOnly.self,
            "/radio/trash/add",
            ["alg": "RT", "songId": String(id), "time": "25"],
            desktopIdentity: true
        )
    }

    static func scrobbleStart(trackID: Int, sourceID: Int) async {
        await sendWeblog(playbackLog(trackID: trackID, sourceID: sourceID, seconds: nil))
    }

    static func scrobble(trackID: Int, sourceID: Int, seconds: Int) async {
        await sendWeblog(playbackLog(trackID: trackID, sourceID: sourceID, seconds: seconds))
    }

    // startplay updates recent plays; play updates listening counts and time.
    static func playbackLog(trackID: Int, sourceID: Int, seconds: Int?) -> [[String: Any]] {
        var body: [String: Any] = [
            "id": trackID, "type": "song", "mainsite": "1", "mainsiteWeb": "1",
            "content": "id=\(sourceID)",
        ]
        if let seconds {
            body.merge([
                "download": 0, "end": "playend", "sourceId": String(sourceID),
                "time": seconds, "wifi": 0, "source": "list",
            ]) { _, value in value }
        }
        return [["action": seconds == nil ? "startplay" : "play", "json": body]]
    }

    private static func sendWeblog(_ log: [[String: Any]]) async {
        guard let data = try? JSONSerialization.data(withJSONObject: log),
              let logs = String(data: data, encoding: .utf8) else { return }
        _ = try? await client.eapi(
            "/feedback/weblog", ["logs": logs], cookieOverrides: ["os": "osx"]
        )
    }
}

private extension KeyedDecodingContainer {
    func losslessString(forKey key: Key) -> String? {
        if let value = try? decode(String.self, forKey: key) { return value }
        if let value = try? decode(Int.self, forKey: key) { return String(value) }
        if let value = try? decode(Int64.self, forKey: key) { return String(value) }
        if let value = try? decode(Double.self, forKey: key) { return String(format: "%.0f", value) }
        return nil
    }
}

private extension Array {
    func chunked(size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

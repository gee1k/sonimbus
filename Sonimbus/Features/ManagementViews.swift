import SwiftUI

private enum CloudUploadFocus: Hashable {
    case source
}

struct CloudUploadView: View {
    @Environment(\.dismiss) private var dismiss

    let onCompleted: () -> Void

    @State private var source = ""
    @State private var songName = ""
    @State private var artist = ""
    @State private var album = ""
    @State private var isUploading = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: CloudUploadFocus?

    var body: some View {
        ZStack {
            TVBackground(tint: TVTheme.magenta)
            ScrollView {
                VStack(spacing: 30) {
                    Image(systemName: "icloud.and.arrow.up.fill")
                        .font(.system(size: 90, weight: .semibold))
                        .foregroundStyle(TVTheme.accent)

                    VStack(spacing: 8) {
                        Text("上传到音乐云盘")
                            .font(.system(size: 48, weight: .bold, design: .rounded))
                        Text("在手机键盘中粘贴可直接下载的 HTTPS 音频链接。")
                            .font(.title3)
                            .foregroundStyle(TVTheme.secondaryText)
                    }

                    formField("音频链接", text: $source)
                        .focused($focusedField, equals: .source)
                    formField("歌曲名（可留空）", text: $songName)
                    HStack(spacing: 22) {
                        formField("歌手（可留空）", text: $artist, width: 439)
                        formField("专辑（可留空）", text: $album, width: 439)
                    }

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(TVTheme.amber)
                            .frame(maxWidth: 900, alignment: .leading)
                    }

                    HStack(spacing: 20) {
                        Button("取消") { dismiss() }
                            .buttonStyle(TVPillButtonStyle())
                            .disabled(isUploading)
                        Button {
                            Task { await upload() }
                        } label: {
                            if isUploading {
                                HStack(spacing: 10) {
                                    ProgressView()
                                    Text("正在下载并上传")
                                }
                            } else {
                                Label("开始上传", systemImage: "icloud.and.arrow.up")
                            }
                        }
                        .buttonStyle(TVPillButtonStyle(prominent: true))
                        .disabled(source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isUploading)
                    }

                    Text("链接只用于本次传输；音频会直接从来源下载并上传到你的网易云账号。")
                        .font(.caption)
                        .foregroundStyle(TVTheme.secondaryText)
                }
                .frame(maxWidth: 1_050)
                .padding(.vertical, 54)
            }
        }
        .onExitCommand {
            if !isUploading { dismiss() }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            focusedField = .source
        }
    }

    private func formField(
        _ title: String,
        text: Binding<String>,
        width: CGFloat = 900
    ) -> some View {
        TextField(title, text: text)
            .font(.title3)
            .frame(width: width)
    }

    @MainActor
    private func upload() async {
        let raw = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw) else {
            errorMessage = MediaTransferError.invalidHTTPSURL.localizedDescription
            return
        }
        isUploading = true
        errorMessage = nil
        do {
            try await MediaTransferService.uploadCloudTrack(
                CloudUploadRequest(
                    sourceURL: url,
                    songName: songName,
                    artist: artist,
                    album: album
                )
            )
            ToastCenter.shared.show("歌曲已上传到音乐云盘")
            onCompleted()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        isUploading = false
    }
}

struct CloudMatchView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var account

    let item: CloudSongItem
    let onCompleted: () -> Void

    @State private var query: String
    @State private var results: [Track] = []
    @State private var isSearching = false
    @State private var matchingID: Int?
    @State private var errorMessage: String?

    init(item: CloudSongItem, onCompleted: @escaping () -> Void) {
        self.item = item
        self.onCompleted = onCompleted
        let initial = [item.songName, item.artist]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        _query = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: 26) {
            HStack(spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("匹配云盘歌曲")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                    Text("为《\(item.songName ?? "云盘歌曲")》选择正确的网易云曲目资料")
                        .font(.headline)
                        .foregroundStyle(TVTheme.secondaryText)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(TVPillButtonStyle())
            }
            .padding(.horizontal, TVTheme.horizontalPadding)
            .padding(.top, 38)

            HStack(spacing: 18) {
                TextField("搜索歌曲或歌手", text: $query)
                    .font(.title3)
                    .onSubmit { Task { await search() } }
                Button {
                    Task { await search() }
                } label: {
                    Label("搜索", systemImage: "magnifyingglass")
                }
                .buttonStyle(TVPillButtonStyle(prominent: true))
                .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSearching)
            }
            .padding(.horizontal, TVTheme.horizontalPadding)

            Group {
                if isSearching {
                    LoadStateView(title: "正在搜索可匹配歌曲")
                } else if let errorMessage {
                    LoadStateView(title: "匹配搜索失败", message: errorMessage) {
                        Task { await search() }
                    }
                } else if results.isEmpty {
                    EmptyStateView(
                        title: "搜索后选择正确曲目",
                        message: "匹配只会更新云盘歌曲资料，不会删除你的音频文件。",
                        symbol: "link"
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 9) {
                            ForEach(results) { track in
                                Button {
                                    Task { await match(track) }
                                } label: {
                                    HStack(spacing: 18) {
                                        ArtworkView(url: track.artworkURL, cornerRadius: 10)
                                            .frame(width: 66, height: 66)
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(track.name)
                                                .font(.system(size: 28, weight: .semibold, design: .rounded))
                                                .lineLimit(1)
                                            Text("\(track.artistNames) · \(track.album.name)")
                                                .font(.system(size: 21, design: .rounded))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if matchingID == track.id {
                                            ProgressView()
                                        } else {
                                            Label("选择", systemImage: "link")
                                                .font(.headline)
                                        }
                                    }
                                    .padding(.horizontal, 20)
                                    .frame(height: 88)
                                }
                                .buttonStyle(TrackRowButtonStyle())
                                .disabled(matchingID != nil)
                            }
                        }
                        .padding(.horizontal, TVTheme.horizontalPadding)
                        .padding(.bottom, 70)
                    }
                }
            }
        }
        .background(TVBackground(tint: .purple))
        .onExitCommand {
            if matchingID == nil { dismiss() }
        }
    }

    @MainActor
    private func search() async {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        isSearching = true
        errorMessage = nil
        do {
            results = try await NeteaseAPI.search(keyword, type: .songs, limit: 20).songs ?? []
        } catch {
            results = []
            errorMessage = error.localizedDescription
        }
        isSearching = false
    }

    @MainActor
    private func match(_ track: Track) async {
        guard let userID = account.profile?.userId else { return }
        matchingID = track.id
        do {
            try await NeteaseAPI.matchCloudSong(
                userID: userID,
                cloudSongID: item.songId,
                targetSongID: track.id
            )
            ToastCenter.shared.show("已匹配为《\(track.name)》")
            onCompleted()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        matchingID = nil
    }
}

struct PlaylistEditView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var account

    let detail: PlaylistDetail

    @State private var name: String
    @State private var description: String
    @State private var coverSource = ""
    @State private var isSaving = false
    @State private var validationMessage: String?

    init(detail: PlaylistDetail) {
        self.detail = detail
        _name = State(initialValue: detail.name)
        _description = State(initialValue: detail.description ?? "")
    }

    var body: some View {
        ZStack {
            TVBackground(tint: .indigo)
            ScrollView {
                VStack(spacing: 30) {
                    ArtworkView(url: detail.artworkURL, cornerRadius: 30, symbol: "music.note.list")
                        .frame(width: 230, height: 230)

                    VStack(spacing: 8) {
                        Text("编辑歌单资料")
                            .font(.system(size: 48, weight: .bold, design: .rounded))
                        Text("标题和描述会立即同步；封面可粘贴 HTTPS 图片链接替换。")
                            .font(.title3)
                            .foregroundStyle(TVTheme.secondaryText)
                    }

                    TextField("歌单名称", text: $name)
                        .font(.title3)
                        .frame(width: 900)
                    TextField("歌单描述", text: $description, axis: .vertical)
                        .font(.title3)
                        .lineLimit(2...4)
                        .frame(width: 900)
                    TextField("新封面 HTTPS 链接（不修改可留空）", text: $coverSource)
                        .font(.title3)
                        .frame(width: 900)

                    if let validationMessage {
                        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(TVTheme.amber)
                            .frame(width: 900, alignment: .leading)
                    }

                    HStack(spacing: 20) {
                        Button("取消") { dismiss() }
                            .buttonStyle(TVPillButtonStyle())
                            .disabled(isSaving)
                        Button {
                            Task { await save() }
                        } label: {
                            if isSaving {
                                HStack(spacing: 10) {
                                    ProgressView()
                                    Text("正在保存")
                                }
                            } else {
                                Label("保存更改", systemImage: "checkmark")
                            }
                        }
                        .buttonStyle(TVPillButtonStyle(prominent: true))
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
                    }
                }
                .padding(.vertical, 48)
            }
        }
        .onExitCommand {
            if !isSaving { dismiss() }
        }
    }

    @MainActor
    private func save() async {
        let rawCover = coverSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let coverURL: URL?
        if rawCover.isEmpty {
            coverURL = nil
        } else if let parsed = URL(string: rawCover), parsed.scheme?.lowercased() == "https" {
            coverURL = parsed
        } else {
            validationMessage = "封面必须是有效的 HTTPS 图片链接"
            return
        }
        isSaving = true
        validationMessage = nil
        if await account.updatePlaylist(
            id: detail.id,
            name: name,
            description: description,
            coverURL: coverURL
        ) {
            dismiss()
        }
        isSaving = false
    }
}

struct TrackCollectionSearchView: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let tracks: [Track]
    var extraSearchTextByID: [Int: String] = [:]
    let onSelect: (Track) -> Void

    @State private var query = ""

    private var filteredTracks: [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Array(tracks.prefix(100)) }
        return tracks.filter { track in
            TrackSearchFilter.matches(
                track,
                query: trimmed,
                extraText: extraSearchTextByID[track.id]
            )
        }
    }

    var body: some View {
        let matches = filteredTracks
        VStack(spacing: 24) {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("在《\(title)》中搜索")
                        .font(.system(size: 46, weight: .bold, design: .rounded))
                        .lineLimit(1)
                    Text("共 \(tracks.count) 首歌曲 · 选中后将从该曲目开始播放完整列表")
                        .font(.headline)
                        .foregroundStyle(TVTheme.secondaryText)
                }
                Spacer()
                Button("返回") { dismiss() }
                    .buttonStyle(TVPillButtonStyle())
            }
            .padding(.horizontal, TVTheme.horizontalPadding)
            .padding(.top, 38)

            TextField("输入歌名、歌手、专辑或文件名筛选", text: $query)
                .font(.title2)
                .padding(.horizontal, TVTheme.horizontalPadding)

            if matches.isEmpty {
                EmptyStateView(
                    title: "没有找到匹配的歌曲",
                    message: "换一个关键词试试。",
                    symbol: "magnifyingglass"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(Array(matches.prefix(200).enumerated()), id: \.offset) { offset, track in
                            Button {
                                onSelect(track)
                                dismiss()
                            } label: {
                                HStack(spacing: 18) {
                                    Text("\(offset + 1)")
                                        .font(.system(size: 26, weight: .medium, design: .rounded).monospacedDigit())
                                        .opacity(0.58)
                                        .frame(width: 52)
                                    ArtworkView(
                                        url: track.album.picUrl.flatMap { ArtworkURL.make($0, size: 160) },
                                        cornerRadius: 10
                                    )
                                    .frame(width: 60, height: 60)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(track.name)
                                            .font(.system(size: 29, weight: .semibold, design: .rounded))
                                            .lineLimit(1)
                                        Text(
                                            track.artistNames + (track.album.name.isEmpty ? "" : " · \(track.album.name)")
                                        )
                                        .font(.system(size: 21, design: .rounded))
                                        .opacity(0.62)
                                        .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(DisplayFormatter.duration(track.duration))
                                        .font(.system(size: 23, design: .rounded).monospacedDigit())
                                        .opacity(0.62)
                                }
                                .padding(.horizontal, 18)
                                .frame(height: 82)
                            }
                            .buttonStyle(TrackRowButtonStyle())
                        }
                    }
                    .padding(.horizontal, TVTheme.horizontalPadding)
                    .padding(.bottom, 70)
                }
            }
        }
        .background(TVBackground(tint: .indigo))
        .onExitCommand { dismiss() }
    }
}

struct SongCommentsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var account

    let track: Track

    @State private var hotComments: [SongComment] = []
    @State private var comments: [SongComment] = []
    @State private var total = 0
    @State private var hasMore = false
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var pendingLikeIDs = Set<Int>()

    var body: some View {
        VStack(spacing: 24) {
            HStack(spacing: 24) {
                ArtworkView(
                    url: track.album.picUrl.flatMap { ArtworkURL.make($0, size: 160) },
                    cornerRadius: 14
                )
                .frame(width: 84, height: 84)
                VStack(alignment: .leading, spacing: 6) {
                    Text("歌曲评论")
                        .font(.system(size: 46, weight: .bold, design: .rounded))
                    Text("\(track.name) · \(track.artistNames)\(total > 0 ? " · 共 \(DisplayFormatter.playCount(total)) 条" : "")")
                        .font(.headline)
                        .foregroundStyle(TVTheme.secondaryText)
                        .lineLimit(1)
                }
                Spacer()
                Button("返回") { dismiss() }
                    .buttonStyle(TVPillButtonStyle())
            }
            .padding(.horizontal, TVTheme.horizontalPadding)
            .padding(.top, 38)
            .focusSection()

            Group {
                if isLoading {
                    LoadStateView(title: "正在载入评论")
                } else if let errorMessage, hotComments.isEmpty, comments.isEmpty {
                    LoadStateView(title: "暂时无法载入评论", message: errorMessage) {
                        Task { await loadInitial() }
                    }
                } else if hotComments.isEmpty && comments.isEmpty {
                    EmptyStateView(
                        title: "这首歌还没有评论",
                        message: "去网易云音乐 App 留下第一条热评吧。",
                        symbol: "text.bubble"
                    )
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            if !hotComments.isEmpty {
                                Text("热门评论")
                                    .font(.title3.bold())
                                    .foregroundStyle(TVTheme.accent)
                                    .padding(.top, 6)
                                ForEach(hotComments) { comment in
                                    commentCard(comment)
                                }
                            }
                            if !comments.isEmpty {
                                Text("最新评论")
                                    .font(.title3.bold())
                                    .foregroundStyle(TVTheme.secondaryText)
                                    .padding(.top, hotComments.isEmpty ? 6 : 22)
                                ForEach(comments) { comment in
                                    commentCard(comment)
                                }
                            }
                            if hasMore {
                                HStack {
                                    Spacer()
                                    Button {
                                        Task { await loadMore() }
                                    } label: {
                                        if isLoadingMore {
                                            HStack(spacing: 10) {
                                                ProgressView()
                                                Text("载入中")
                                            }
                                        } else {
                                            Label("载入更多评论", systemImage: "chevron.down")
                                        }
                                    }
                                    .buttonStyle(TVPillButtonStyle())
                                    .disabled(isLoadingMore)
                                    Spacer()
                                }
                                .padding(.vertical, 16)
                            }
                        }
                        .padding(.horizontal, TVTheme.horizontalPadding)
                        .padding(.bottom, 70)
                    }
                }
            }
        }
        .background(TVBackground(tint: TVTheme.magenta))
        .task(id: track.id) { await loadInitial() }
        .onExitCommand { dismiss() }
    }

    private func commentCard(_ comment: SongComment) -> some View {
        Button {
            Task { await toggleLike(comment) }
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    ArtworkView(url: comment.user.avatarArtworkURL, cornerRadius: 24, symbol: "person.fill")
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(comment.user.nickname)
                            .font(.headline)
                            .lineLimit(1)
                        if let timeLabel = commentTimeLabel(comment) {
                            Text(timeLabel)
                                .font(.caption)
                                .opacity(0.58)
                        }
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: comment.liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                            .foregroundStyle(comment.liked ? TVTheme.accent : .primary)
                        Text(DisplayFormatter.playCount(comment.likedCount))
                            .monospacedDigit()
                    }
                    .font(.callout.weight(.semibold))
                    .opacity(comment.liked ? 1 : 0.72)
                }

                Text(comment.content)
                    .font(.system(size: 27, weight: .regular, design: .rounded))
                    .lineSpacing(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let replied = comment.replied, let repliedContent = replied.content {
                    Text("回复 @\(replied.user?.nickname ?? "网友")：\(repliedContent)")
                        .font(.callout)
                        .opacity(0.62)
                        .lineLimit(3)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(22)
        }
        .buttonStyle(TVCardButtonStyle(cornerRadius: 22, contentPadding: 0, focusedScale: 1.014))
        .disabled(pendingLikeIDs.contains(comment.id))
    }

    private func commentTimeLabel(_ comment: SongComment) -> String? {
        if let timeStr = comment.timeStr, !timeStr.isEmpty { return timeStr }
        return DisplayFormatter.relativePlayTime(comment.time)
    }

    @MainActor
    private func loadInitial() async {
        isLoading = true
        errorMessage = nil
        do {
            let page = try await NeteaseAPI.songComments(songID: track.id, limit: 20, offset: 0)
            guard !Task.isCancelled else { return }
            hotComments = page.hotComments
            comments = deduplicated(page.comments)
            total = page.total
            hasMore = page.more
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    @MainActor
    private func loadMore() async {
        guard !isLoadingMore, hasMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await NeteaseAPI.songComments(
                songID: track.id,
                limit: 20,
                offset: comments.count
            )
            guard !Task.isCancelled else { return }
            comments = deduplicated(comments + page.comments)
            if page.total > 0 { total = page.total }
            hasMore = page.more && !page.comments.isEmpty
        } catch is CancellationError {
            return
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }

    @MainActor
    private func toggleLike(_ comment: SongComment) async {
        guard account.isLoggedIn else {
            ToastCenter.shared.show("登录后即可给评论点赞")
            return
        }
        guard pendingLikeIDs.insert(comment.id).inserted else { return }
        defer { pendingLikeIDs.remove(comment.id) }
        let shouldLike = !comment.liked
        applyLikeChange(commentID: comment.id, liked: shouldLike)
        do {
            try await NeteaseAPI.likeComment(songID: track.id, commentID: comment.id, like: shouldLike)
        } catch {
            applyLikeChange(commentID: comment.id, liked: !shouldLike)
            ToastCenter.shared.show(error.localizedDescription)
        }
    }

    private func applyLikeChange(commentID: Int, liked: Bool) {
        let delta = liked ? 1 : -1
        for index in hotComments.indices where hotComments[index].id == commentID {
            hotComments[index].liked = liked
            hotComments[index].likedCount = max(0, hotComments[index].likedCount + delta)
        }
        for index in comments.indices where comments[index].id == commentID {
            comments[index].liked = liked
            comments[index].likedCount = max(0, comments[index].likedCount + delta)
        }
    }

    private func deduplicated(_ items: [SongComment]) -> [SongComment] {
        var seen = Set<Int>()
        return items.filter { seen.insert($0.id).inserted }
    }
}

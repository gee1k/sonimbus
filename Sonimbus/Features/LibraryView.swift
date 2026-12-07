import SwiftUI

struct LibraryView: View {
    @Environment(AccountStore.self) private var account
    @State private var showLogin = false
    @State private var showAccounts = false
    @State private var isRefreshing = false
    @State private var showCreatePlaylist = false
    @State private var playlistPendingDeletion: PlaylistSummary?

    private var otherPlaylists: [PlaylistSummary] {
        guard let likedID = account.likedSongsPlaylist?.id else { return account.playlists }
        return account.playlists.filter { $0.id != likedID }
    }

    var body: some View {
        Group {
            if account.isBootstrapping || account.isSwitchingAccount {
                LoadStateView(title: "正在同步资料库")
                    .background(TVBackground(tint: .indigo))
            } else if account.isLoggedIn {
                loggedInView
            } else if account.hasAuthenticationCookie {
                accountSyncFailedView
            } else {
                loggedOutView
            }
        }
        .fullScreenCover(isPresented: $showAccounts) { AccountsView() }
        .fullScreenCover(isPresented: $showLogin) { LoginView() }
        .fullScreenCover(isPresented: $showCreatePlaylist) { CreatePlaylistView() }
        .alert(
            "删除歌单？",
            isPresented: Binding(
                get: { playlistPendingDeletion != nil },
                set: { if !$0 { playlistPendingDeletion = nil } }
            )
        ) {
            Button("取消", role: .cancel) { playlistPendingDeletion = nil }
            Button("删除", role: .destructive) {
                guard let playlist = playlistPendingDeletion else { return }
                playlistPendingDeletion = nil
                Task { await account.deletePlaylist(playlist) }
            }
        } message: {
            Text("《\(playlistPendingDeletion?.name ?? "这个歌单")》会从网易云音乐账号中永久删除，此操作无法撤销。")
        }
    }

    private var loggedInView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 50) {
                profileHeader
                if let liked = account.likedSongsPlaylist {
                    NavigationLink(value: AppRoute.playlist(liked.id)) {
                        HStack(spacing: 30) {
                            ZStack {
                                LinearGradient(colors: [TVTheme.magenta, TVTheme.accent], startPoint: .topLeading, endPoint: .bottomTrailing)
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 72, weight: .bold))
                            }
                            .frame(width: 180, height: 180)
                            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                            VStack(alignment: .leading, spacing: 8) {
                                Text("我喜欢的音乐").font(.system(size: 32, weight: .bold))
                                Text("\(liked.trackCount) 首歌曲")
                                    .font(.headline)
                                    .opacity(0.62)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.title2)
                        }
                        .padding(30)
                    }
                    .buttonStyle(TVCardButtonStyle(cornerRadius: 32, contentPadding: 0, focusedScale: 1.018))
                    .padding(.horizontal, TVTheme.horizontalPadding)
                    .id(AppRoute.playlist(liked.id))
                }

                HStack(spacing: 30) {
                    NavigationLink(value: AppRoute.recents) {
                        LibraryShortcutCard(
                            title: "最近播放",
                            subtitle: "网易云账号中的听歌记录",
                            symbol: "clock.fill",
                            colors: [.indigo, .blue]
                        )
                    }
                    .buttonStyle(TVHeroButtonStyle())
                    .id(AppRoute.recents)

                    NavigationLink(value: AppRoute.cloud) {
                        LibraryShortcutCard(
                            title: "音乐云盘",
                            subtitle: "播放你上传到云盘的歌曲",
                            symbol: "icloud.fill",
                            colors: [TVTheme.magenta, .purple]
                        )
                    }
                    .buttonStyle(TVHeroButtonStyle())
                    .id(AppRoute.cloud)
                }
                .padding(.horizontal, TVTheme.horizontalPadding)
                .focusSection()

                if !account.likedAlbums.isEmpty {
                    HorizontalShelf(title: "收藏的专辑") {
                        ForEach(account.likedAlbums) { album in
                            AlbumCard(album: album)
                                .id(AppRoute.album(album.id))
                        }
                    }
                }

                if !account.likedArtists.isEmpty {
                    HorizontalShelf(title: "关注的歌手") {
                        ForEach(account.likedArtists) { artist in
                            ArtistCard(artist: artist)
                                .id(AppRoute.artist(artist.id))
                        }
                    }
                }

                if otherPlaylists.isEmpty {
                    VStack(alignment: .leading, spacing: 18) {
                        SectionTitle(title: "我的歌单", subtitle: "创建与收藏的全部歌单")
                        EmptyStateView(
                            title: "还没有其他歌单",
                            message: "你创建或收藏的歌单会出现在这里。",
                            symbol: "music.note.list"
                        )
                        .frame(height: 210)
                    }
                } else {
                    HorizontalShelf(title: "我的歌单", subtitle: "创建与收藏的全部歌单") {
                        ForEach(otherPlaylists) { playlist in
                            PlaylistCard(playlist: playlist)
                                .id(AppRoute.playlist(playlist.id))
                                .contextMenu {
                                    if account.ownsPlaylist(id: playlist.id) {
                                        Button("删除歌单", role: .destructive) {
                                            playlistPendingDeletion = playlist
                                        }
                                    }
                                }
                        }
                    }
                }
                }
                .padding(.top, 42)
                .padding(.bottom, 80)
                .id(RootContentAnchor.top)
            }
            .background(TVBackground(tint: .indigo))
            .resetScrollOnRootTabActivation(using: proxy)
        }
    }

    private var profileHeader: some View {
        HStack(spacing: 26) {
            ArtworkView(
                url: account.profile?.avatarUrl.flatMap { ArtworkURL.make($0, size: 240) },
                cornerRadius: 55,
                symbol: "person.fill"
            )
            .frame(width: 110, height: 110)
            VStack(alignment: .leading, spacing: 6) {
                Text(account.profile?.nickname ?? "网易云用户")
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                MembershipStatusBadge(label: account.membershipLabel, isVIP: account.isVIP)
                if let signature = account.profile?.signature, !signature.isEmpty {
                    Text(signature)
                        .font(.system(size: 21, weight: .regular, design: .rounded))
                        .foregroundStyle(TVTheme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button {
                showCreatePlaylist = true
            } label: {
                Label("新建歌单", systemImage: "plus")
            }
            .buttonStyle(TVPillButtonStyle())
            NavigationLink(value: AppRoute.settings) {
                Label("设置", systemImage: "gearshape.fill")
            }
            .buttonStyle(TVPillButtonStyle())
            .id(AppRoute.settings)
            Button {
                Task {
                    isRefreshing = true
                    await account.refreshLibrary(showFeedback: true)
                    isRefreshing = false
                }
            } label: {
                if isRefreshing {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("刷新中")
                    }
                } else {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(TVPillButtonStyle())
            .disabled(isRefreshing)
            Button { showAccounts = true } label: {
                Label("切换账号", systemImage: "person.2.fill")
            }
            .buttonStyle(TVPillButtonStyle())
            .accessibilityIdentifier("manage-accounts")
        }
        .padding(.horizontal, TVTheme.horizontalPadding)
        .focusSection()
    }

    private var loggedOutView: some View {
        ZStack {
            TVBackground(tint: .indigo)
            VStack(spacing: 28) {
                ZStack {
                    Circle().fill(TVTheme.accent.opacity(0.16))
                    Image(systemName: "person.crop.circle.badge.plus")
                        .font(.system(size: 94, weight: .medium))
                        .foregroundStyle(TVTheme.accent)
                }
                .frame(width: 180, height: 180)
                Text("让音乐回到你的客厅")
                    .font(.system(size: 48, weight: .bold, design: .rounded))
                Text("扫码登录后，歌单、收藏和每日推荐会自动同步。")
                    .font(.title3)
                    .foregroundStyle(TVTheme.secondaryText)
                Button("扫码登录") { showLogin = true }
                    .buttonStyle(TVPillButtonStyle(prominent: true))
                if !account.savedAccounts.isEmpty {
                    Button("选择已保存的账号") { showAccounts = true }
                        .buttonStyle(TVPillButtonStyle())
                }
            }
        }
    }

    private var accountSyncFailedView: some View {
        ZStack {
            TVBackground(tint: .indigo)
            VStack(spacing: 26) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 92, weight: .medium))
                    .foregroundStyle(TVTheme.amber)
                Text("登录状态暂时无法同步")
                    .font(.system(size: 46, weight: .bold, design: .rounded))
                Text(account.bootstrapError ?? "登录凭证仍保存在这台 Apple TV 上，不需要重新扫码。")
                    .font(.title3)
                    .foregroundStyle(TVTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 780)
                HStack(spacing: 18) {
                    Button {
                        Task { await account.bootstrap() }
                    } label: {
                        Label("重试同步", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(TVPillButtonStyle(prominent: true))

                    Button("重新扫码") { showLogin = true }
                        .buttonStyle(TVPillButtonStyle())
                    if !account.savedAccounts.isEmpty {
                        Button("切换账号") { showAccounts = true }
                            .buttonStyle(TVPillButtonStyle())
                    }
                }
            }
        }
    }
}

private struct CreatePlaylistView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var account

    @State private var name = ""
    @State private var isPrivate = false
    @State private var isCreating = false

    var body: some View {
        ZStack {
            TVBackground(tint: .indigo)
            VStack(spacing: 34) {
                ZStack {
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [TVTheme.magenta, TVTheme.accent],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: "music.note.list")
                        .font(.system(size: 92, weight: .semibold))
                }
                .frame(width: 220, height: 220)

                VStack(spacing: 9) {
                    Text("新建歌单")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                    Text("创建后会立即同步到你的网易云音乐账号。")
                        .font(.title3)
                        .foregroundStyle(TVTheme.secondaryText)
                }

                TextField("输入歌单名称", text: $name)
                    .font(.title2)
                    .frame(width: 780)

                HStack(spacing: 22) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("隐私歌单")
                            .font(.headline)
                        Text("只有你自己可以查看。")
                            .font(.caption)
                            .foregroundStyle(TVTheme.secondaryText)
                    }
                    Spacer()
                    Toggle("隐私歌单", isOn: $isPrivate)
                        .labelsHidden()
                }
                .padding(24)
                .frame(width: 780)
                .glassPanel(cornerRadius: 24)

                HStack(spacing: 20) {
                    Button("取消") { dismiss() }
                        .buttonStyle(TVPillButtonStyle())
                        .disabled(isCreating)
                    Button {
                        Task {
                            isCreating = true
                            if await account.createPlaylist(name: name, isPrivate: isPrivate) {
                                dismiss()
                            }
                            isCreating = false
                        }
                    } label: {
                        if isCreating {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("创建中")
                            }
                        } else {
                            Label("创建", systemImage: "plus")
                        }
                    }
                    .buttonStyle(TVPillButtonStyle(prominent: true))
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCreating)
                }
            }
        }
        .onExitCommand {
            if !isCreating { dismiss() }
        }
    }
}

private struct LibraryShortcutCard: View {
    let title: String
    let subtitle: String
    let symbol: String
    let colors: [Color]

    var body: some View {
        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            .frame(maxWidth: .infinity, minHeight: 190, maxHeight: 190)
            .overlay(alignment: .trailing) {
                Image(systemName: symbol)
                    .font(.system(size: 92, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.24))
                    .padding(.trailing, 42)
            }
            .overlay(alignment: .leading) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                    Text(subtitle)
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.76))
                }
                .padding(34)
            }
            .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }
}

struct RecentPlaysView: View {
    private enum HeaderFocus: Hashable {
        case range
    }

    @Environment(\.openNowPlaying) private var openNowPlaying
    @Environment(\.playbackFocusRestorationRequest) private var restorationRequest
    @Environment(AccountStore.self) private var account
    @Environment(PlayerService.self) private var player
    @Environment(ContentStore.self) private var contentStore
    @Namespace private var focusScope

    @State private var weekOnly: Bool? = nil
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadGeneration = 0
    @FocusState private var focusedHeaderAction: HeaderFocus?

    private var contentKey: ContentStore.PlayRecordsKey? {
        (account.profile?.userId).map {
            ContentStore.PlayRecordsKey(userID: $0, weekOnly: weekOnly)
        }
    }

    private var cachedRecords: [PlayRecordItem]? {
        contentKey.flatMap { contentStore.playRecords.value(for: $0) }
    }

    private var records: [PlayRecordItem] { cachedRecords ?? [] }

    private var visibleRecords: [PlayRecordItem] {
        let visibleIDs = Set(player.visibleTracks(records.map(\.song)).map(\.id))
        return records.filter { visibleIDs.contains($0.song.id) }
    }

    var body: some View {
        VStack(spacing: 26) {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(weekOnly == nil ? "最近播放" : "听歌排行")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                    Text("与网易云音乐账号同步的听歌记录")
                        .font(.headline)
                        .foregroundStyle(TVTheme.secondaryText)
                }
                Spacer()
                Picker("时间范围", selection: $weekOnly) {
                    Text("最近播放").tag(Optional<Bool>.none)
                    Text("本周排行").tag(Optional(true))
                    Text("总排行").tag(Optional(false))
                }
                .pickerStyle(.segmented)
                .frame(width: 600)
                .focused($focusedHeaderAction, equals: .range)
                .prefersDefaultFocus(
                    !isLoading && visibleRecords.isEmpty && restorationRequest == nil,
                    in: focusScope
                )
                Button {
                    player.play(visibleRecords.map(\.song), source: .recent)
                    openNowPlaying?(.action(.recentHistory, .play))
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                }
                .buttonStyle(TVPillButtonStyle(prominent: true))
                .playbackOriginFocus(.action(.recentHistory, .play))
                .disabled(visibleRecords.isEmpty)

            }
            .padding(.horizontal, TVTheme.horizontalPadding)
            .padding(.top, 38)
            .focusSection()

            content
        }
        .background(TVBackground(tint: .indigo))
        .tvInitialFocus(
            $focusedHeaderAction,
            target: !isLoading && visibleRecords.isEmpty ? .range : nil,
            in: focusScope
        )
        .task(id: contentKey) { await load() }
        .playbackOriginFocusScope(
            surfaces: [.recentHistory],
            defaultFocus: visibleRecords.isEmpty
                ? nil
                : .action(.recentHistory, .play)
        )
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && cachedRecords == nil {
            LoadStateView(title: "正在同步播放记录")
        } else if let errorMessage, cachedRecords == nil {
            LoadStateView(title: "无法载入播放记录", message: errorMessage) {
                Task { await load() }
            }
        } else if visibleRecords.isEmpty {
            EmptyStateView(
                title: records.isEmpty ? "还没有播放记录" : "没有可显示的歌曲",
                message: records.isEmpty
                    ? "播放记录将在账号同步后显示。"
                    : "歌曲解锁已关闭，暂不可用歌曲已隐藏。",
                symbol: "clock"
            )
        } else {
            let displayedRecords = visibleRecords
            let songs = displayedRecords.map(\.song)
            let entries = TrackListEntry.entries(for: songs)
            ScrollView {
                LazyVStack(spacing: 9) {
                    ForEach(entries) { entry in
                        TrackRow(
                            track: entry.track,
                            index: entry.index,
                            tracks: songs,
                            source: .recent,
                            originSurface: .recentHistory,
                            occurrence: entry.occurrence,
                            trailingAccessoryText: accessoryText(for: displayedRecords[entry.index])
                        )
                    }
                }
                .padding(.horizontal, TVTheme.horizontalPadding)
                .padding(.bottom, 80)
            }
        }
    }

    private func accessoryText(for record: PlayRecordItem) -> String? {
        if weekOnly == nil {
            return DisplayFormatter.relativePlayTime(record.playTime)
        }
        return record.playCount > 0 ? "\(record.playCount) 次" : nil
    }

    @MainActor
    private func load() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        let requestedWeekOnly = weekOnly
        guard let userID = account.profile?.userId else {
            isLoading = false
            return
        }
        let key = ContentStore.PlayRecordsKey(userID: userID, weekOnly: requestedWeekOnly)
        if contentStore.playRecords.value(for: key) != nil {
            isLoading = false
            errorMessage = nil
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            _ = try await contentStore.playRecords.load(for: key) { key in
                if let week = key.weekOnly {
                    return try await NeteaseAPI.playRecords(userID: key.userID, week: week)
                }
                return try await NeteaseAPI.recentSongs()
            }
            guard generation == loadGeneration,
                  !Task.isCancelled,
                  requestedWeekOnly == weekOnly,
                  account.profile?.userId == userID else { return }
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        if generation == loadGeneration { isLoading = false }
    }
}

struct CloudMusicView: View {
    private enum HeaderFocus: Hashable {
        case upload
    }

    @Environment(\.openNowPlaying) private var openNowPlaying
    @Environment(\.playbackFocusRestorationRequest) private var restorationRequest
    @Environment(AccountStore.self) private var account
    @Environment(PlayerService.self) private var player
    @Environment(ContentStore.self) private var contentStore
    @Namespace private var focusScope

    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var loadGeneration = 0
    @State private var showUpload = false
    @State private var showSearch = false
    @State private var pendingSearchTrack: Track?
    @State private var pageIndex = 0
    @State private var matchingItem: CloudSongItem?
    @State private var itemPendingDeletion: CloudSongItem?
    @State private var isDeleting = false
    @FocusState private var focusedHeaderAction: HeaderFocus?

    private var contentKey: Int? { account.profile?.userId }
    private var response: NeteaseAPI.CloudResponse? {
        contentKey.flatMap { contentStore.cloudMusic.value(for: $0) }
    }

    private var entries: [(item: CloudSongItem, track: Track)] {
        (response?.data ?? []).compactMap { item in
            guard let track = item.playableTrack else { return nil }
            return (item, track)
        }
    }
    private var tracks: [Track] { entries.map(\.track) }

    var body: some View {
        let alignedEntries = entries
        let allTracks = alignedEntries.map(\.track)
        let page = TrackListPage(itemCount: alignedEntries.count, index: pageIndex)

        VStack(spacing: 26) {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("音乐云盘")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                    Text(storageDescription(count: alignedEntries.count))
                        .font(.headline)
                        .foregroundStyle(TVTheme.secondaryText)
                }
                Spacer()
                Button {
                    showUpload = true
                } label: {
                    Label("上传音乐", systemImage: "icloud.and.arrow.up")
                }
                .buttonStyle(TVPillButtonStyle())
                .focused($focusedHeaderAction, equals: .upload)
                .prefersDefaultFocus(restorationRequest == nil, in: focusScope)
                if !allTracks.isEmpty {
                    Button {
                        showSearch = true
                    } label: {
                        Label("搜索云盘", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(TVPillButtonStyle())
                }
                if page.count > 1 {
                    Menu("第 \(page.index + 1) / \(page.count) 页") {
                        ForEach(0..<page.count, id: \.self) { index in
                            let target = TrackListPage(itemCount: alignedEntries.count, index: index)
                            Button("第 \(index + 1) 页 · \(target.range.lowerBound + 1)–\(target.range.upperBound) 首") {
                                pageIndex = index
                            }
                        }
                    }
                    .buttonStyle(TVPillButtonStyle())
                }
                Button {
                    player.play(allTracks, source: .cloud)
                    openNowPlaying?(.action(.cloud, .play))
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                }
                .buttonStyle(TVPillButtonStyle(prominent: true))
                .playbackOriginFocus(.action(.cloud, .play))
                .disabled(allTracks.isEmpty)

            }
            .padding(.horizontal, TVTheme.horizontalPadding)
            .padding(.top, 38)
            .focusSection()

            content(entries: alignedEntries, allTracks: allTracks, page: page)
        }
        .background(TVBackground(tint: TVTheme.magenta))
        .tvInitialFocus($focusedHeaderAction, target: .upload, in: focusScope)
        .task(id: contentKey) { await load() }
        .fullScreenCover(isPresented: $showUpload) {
            CloudUploadView {
                Task { await load(forceRefresh: true) }
            }
        }
        .fullScreenCover(isPresented: $showSearch, onDismiss: {
            handlePendingSearchTrack(in: allTracks)
        }) {
            let fileNames = Dictionary(
                alignedEntries.compactMap { entry in
                    entry.item.fileName.map { (entry.track.id, $0) }
                },
                uniquingKeysWith: { first, _ in first }
            )
            TrackCollectionSearchView(
                title: "音乐云盘",
                tracks: allTracks,
                extraSearchTextByID: fileNames
            ) { selectedTrack in
                pendingSearchTrack = selectedTrack
            }
        }
        .fullScreenCover(item: $matchingItem) { item in
            CloudMatchView(item: item) {
                Task { await load(forceRefresh: true) }
            }
        }
        .alert(
            "从音乐云盘删除？",
            isPresented: Binding(
                get: { itemPendingDeletion != nil },
                set: { if !$0 { itemPendingDeletion = nil } }
            )
        ) {
            Button("取消", role: .cancel) { itemPendingDeletion = nil }
            Button("删除", role: .destructive) {
                guard let item = itemPendingDeletion else { return }
                itemPendingDeletion = nil
                Task { await delete(item) }
            }
        } message: {
            Text("《\(itemPendingDeletion?.songName ?? "这首歌曲")》会从你的网易云音乐云盘中永久删除。")
        }
        .playbackOriginFocusScope(surfaces: [.cloud])
    }

    private func storageDescription(count: Int) -> String {
        guard let size = response?.size, let maxSize = response?.maxSize, maxSize > 0 else {
            return count > 0 ? "共 \(count) 首歌曲" : "播放你上传到网易云音乐的歌曲"
        }
        let used = String(format: "%.1f", Double(size) / 1_073_741_824)
        let total = String(format: "%.0f", Double(maxSize) / 1_073_741_824)
        return count > 0
            ? "共 \(count) 首 · 已使用 \(used) GB / \(total) GB"
            : "已使用 \(used) GB / \(total) GB"
    }

    @ViewBuilder
    private func content(
        entries: [(item: CloudSongItem, track: Track)],
        allTracks: [Track],
        page: TrackListPage
    ) -> some View {
        if isLoading && response == nil {
            LoadStateView(title: "正在同步音乐云盘")
        } else if let errorMessage, response == nil {
            LoadStateView(title: "无法载入音乐云盘", message: errorMessage) {
                Task { await load() }
            }
        } else if entries.isEmpty {
            EmptyStateView(
                title: "云盘还没有歌曲",
                message: "在网易云音乐客户端上传的音乐会出现在这里。",
                symbol: "icloud"
            )
        } else {
            let trackEntries = TrackListEntry.entries(for: allTracks)
            ScrollView {
                LazyVStack(spacing: 9) {
                    ForEach(trackEntries[page.range]) { entry in
                        let cloudItem = entries[entry.index].item
                        TrackRow(
                            track: entry.track,
                            index: entry.index,
                            tracks: allTracks,
                            source: .cloud,
                            originSurface: .cloud,
                            occurrence: entry.occurrence,
                            cloudMatchAction: { matchingItem = cloudItem },
                            cloudDeleteAction: { itemPendingDeletion = cloudItem }
                        )
                    }
                    if page.count > 1 {
                        HStack(spacing: 24) {
                            Button("上一页") { pageIndex = page.index - 1 }
                                .disabled(page.index == 0)
                            Text("\(page.range.lowerBound + 1)–\(page.range.upperBound) / \(entries.count) 首")
                                .foregroundStyle(TVTheme.secondaryText)
                            Button("下一页") { pageIndex = page.index + 1 }
                                .disabled(page.index + 1 == page.count)
                        }
                        .buttonStyle(TVPillButtonStyle())
                        .padding(.vertical, 24)
                    }
                }
                .padding(.horizontal, TVTheme.horizontalPadding)
                .padding(.bottom, 80)
            }
            .id(page.index)
        }
    }

    private func handlePendingSearchTrack(in allTracks: [Track]) {
        guard let selectedTrack = pendingSearchTrack else { return }
        pendingSearchTrack = nil
        let occurrences = TrackOccurrenceCounter.occurrences(for: allTracks)
        let origin: PlaybackOriginFocus
        if let index = allTracks.firstIndex(where: { $0.id == selectedTrack.id }) {
            pageIndex = index / TrackListPage.size
            origin = .track(.cloud, trackID: selectedTrack.id, occurrence: occurrences[index])
        } else {
            origin = .action(.cloud, .play)
        }
        player.play(allTracks, source: .cloud, startingAt: selectedTrack)
        openNowPlaying?(origin)
    }

    @MainActor
    private func load(forceRefresh: Bool = false) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        guard let contentKey else {
            isLoading = false
            errorMessage = "登录后才能使用音乐云盘"
            return
        }
        if !forceRefresh, contentStore.cloudMusic.value(for: contentKey) != nil {
            isLoading = false
            errorMessage = nil
            return
        }
        isLoading = contentStore.cloudMusic.value(for: contentKey) == nil
        errorMessage = nil
        do {
            if forceRefresh {
                _ = try await contentStore.cloudMusic.refresh(for: contentKey) { _ in
                    try await NeteaseAPI.allCloudSongs()
                }
            } else {
                _ = try await contentStore.cloudMusic.load(for: contentKey) { _ in
                    try await NeteaseAPI.allCloudSongs()
                }
            }
            guard generation == loadGeneration, !Task.isCancelled else { return }
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        if generation == loadGeneration { isLoading = false }
    }

    @MainActor
    private func delete(_ item: CloudSongItem) async {
        guard account.isLoggedIn, !isDeleting else { return }
        isDeleting = true
        do {
            try await NeteaseAPI.deleteCloudSong(id: item.songId)
            ToastCenter.shared.show("已从音乐云盘删除《\(item.songName ?? "歌曲")》")
            await load(forceRefresh: true)
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
        isDeleting = false
    }
}

struct PlaybackSettingsView: View {
    private enum InitialFocus: Hashable {
        case quality
    }

    @Environment(PlayerService.self) private var player
    @Namespace private var focusScope
    @FocusState private var focusedInitialControl: InitialFocus?

    var body: some View {
        VStack(alignment: .leading, spacing: 44) {
            HStack(spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("播放设置")
                        .font(.system(size: 52, weight: .bold, design: .rounded))
                    Text("根据账号权限选择音质，不可用时会逐级回落到可播放音质。")
                        .font(.title3)
                        .foregroundStyle(TVTheme.secondaryText)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 18) {
                Text("首选音质")
                    .font(.title2.bold())
                Picker(
                    "首选音质",
                    selection: Binding(
                        get: { player.preferredQuality },
                        set: { player.setPreferredQuality($0) }
                    )
                ) {
                    ForEach(AudioQuality.allCases) { quality in
                        Text(quality.displayName).tag(quality)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .focused($focusedInitialControl, equals: .quality)
                .prefersDefaultFocus(true, in: focusScope)
            }

            PlaybackSettingsToggle(
                title: "歌词翻译与罗马音",
                description: "关闭后播放页只保留原文歌词。",
                isOn: Binding(
                    get: { player.showsTranslatedLyrics },
                    set: { player.setShowsTranslatedLyrics($0) }
                )
            )

            PlaybackSettingsToggle(
                title: "歌曲解锁",
                description: "开启后显示不可用歌曲，并尝试波点补全；关闭后不访问第三方服务。",
                isOn: Binding(
                    get: { player.enablesAlternativeSources },
                    set: { player.setEnablesAlternativeSources($0) }
                )
            )

            Spacer()
        }
        .padding(.horizontal, 150)
        .padding(.top, 90)
        .background(TVBackground(tint: .purple))
        .tvInitialFocus($focusedInitialControl, target: .quality, in: focusScope)
    }
}

private struct PlaybackSettingsToggle: View {
    let title: String
    let description: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 28) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.title2.bold())
                Text(description)
                    .font(.headline)
                    .foregroundStyle(TVTheme.secondaryText)
                    .lineLimit(2)
            }
            .layoutPriority(1)
            Spacer()
            Toggle(title, isOn: $isOn)
                .labelsHidden()
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 24)
        .glassPanel(cornerRadius: 28)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
    }
}


struct AccountsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var account
    @State private var showLogin = false
    @State private var accountToRemove: UserProfile?

    var body: some View {
        ZStack {
            TVBackground(tint: .indigo)
            VStack(alignment: .leading, spacing: 30) {
                Text("账号").font(.system(size: 46, weight: .bold, design: .rounded))
                Text("选择账号即可切换资料库。登录凭证仅保存在这台 Apple TV 的钥匙串中。")
                    .foregroundStyle(TVTheme.secondaryText)
                ScrollView {
                    LazyVStack(spacing: 18) {
                        ForEach(account.savedAccounts, id: \.userId) { profile in
                            HStack(spacing: 24) {
                                Button {
                                    if account.profile?.userId == profile.userId { dismiss() }
                                    else {
                                        Task {
                                            await account.switchAccount(userID: profile.userId)
                                            if account.isLoggedIn { dismiss() }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 24) {
                                        ArtworkView(url: profile.avatarUrl.flatMap { ArtworkURL.make($0, size: 160) }, cornerRadius: 40, symbol: "person.fill")
                                            .frame(width: 80, height: 80)
                                        Text(profile.nickname).font(.title3.bold())
                                        Spacer()
                                        if account.profile?.userId == profile.userId {
                                            Label("当前账号", systemImage: "checkmark.circle.fill")
                                        }
                                    }
                                    .padding(24)
                                }
                                .buttonStyle(TVCardButtonStyle(cornerRadius: 24, contentPadding: 0))
                                .accessibilityIdentifier("account-\(profile.userId)")
                                Button("移除", role: .destructive) { accountToRemove = profile }
                                    .buttonStyle(TVPillButtonStyle(destructive: true))
                            }
                        }
                    }
                    .padding(20)
                }
                if let error = account.bootstrapError {
                    Text(error).foregroundStyle(TVTheme.accent)
                } else if !account.isLoggedIn && account.hasBootstrapped && !account.isSwitchingAccount {
                    Text("账号凭证可能已过期，请扫码重新登录。").foregroundStyle(TVTheme.secondaryText)
                }
                HStack(spacing: 24) {
                    Button("添加账号") { showLogin = true }
                        .buttonStyle(TVPillButtonStyle(prominent: true))
                        .accessibilityIdentifier("add-account")
                    Button("返回") { dismiss() }
                        .buttonStyle(TVPillButtonStyle())
                    if account.isSwitchingAccount || account.isBootstrapping { ProgressView() }
                }
            }
            .padding(.horizontal, 140)
            .padding(.vertical, 60)
            .disabled(account.isSwitchingAccount || account.isBootstrapping)
        }
        .fullScreenCover(isPresented: $showLogin) { LoginView() }
        .alert("从本机移除账号？", isPresented: Binding(
            get: { accountToRemove != nil },
            set: { if !$0 { accountToRemove = nil } }
        )) {
            Button("取消", role: .cancel) { accountToRemove = nil }
            Button("移除", role: .destructive) {
                if let profile = accountToRemove { account.removeSavedAccount(userID: profile.userId) }
                accountToRemove = nil
            }
        } message: {
            Text("移除《\(accountToRemove?.nickname ?? "")》在这台 Apple TV 上保存的登录凭证，之后可重新扫码添加。网易云账号和歌单不受影响。")
        }
        .onExitCommand { if !account.isSwitchingAccount { dismiss() } }
    }
}

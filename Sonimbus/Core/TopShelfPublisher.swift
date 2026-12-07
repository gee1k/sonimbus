import Foundation
import TVServices

@MainActor
enum TopShelfPublisher {
    private static let ioQueue = DispatchQueue(label: "com.svend.sonimbus.top-shelf", qos: .utility)

    static func clear() {
        guard !NeteaseClient.usesUITestFixture else { return }
        ioQueue.async {
            if TopShelfSnapshotStore.write(nil) {
                Task { @MainActor in
                    TVTopShelfContentProvider.topShelfContentDidChange()
                }
            }
        }
    }

    static func update(account: AccountStore, player: PlayerService) {
        guard !NeteaseClient.usesUITestFixture else { return }
        guard let userID = account.profile?.userId, account.isLoggedIn else {
            clear()
            return
        }
        let playlists = account.playlists.sorted { $0.isLikedSongsList && !$1.isLikedSongsList }
        let snapshot = TopShelfSnapshot(
            accountID: userID,
            recentTracks: player.recentTracks.prefix(12).map {
                .init(id: $0.id, title: $0.name, imageURL: $0.artworkURL)
            },
            playlists: playlists.prefix(12).map {
                .init(id: $0.id, title: $0.isLikedSongsList ? "我喜欢的音乐" : $0.name, imageURL: $0.artworkURL)
            }
        )
        ioQueue.async {
            guard TopShelfSnapshotStore.read() != snapshot else { return }
            if TopShelfSnapshotStore.write(snapshot) {
                Task { @MainActor in
                    TVTopShelfContentProvider.topShelfContentDidChange()
                }
            }
        }
    }
}

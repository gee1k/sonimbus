import Foundation
import Observation

@MainActor
@Observable
final class ContentCache<Key: Hashable, Value> {
    typealias Loader = (Key) async throws -> Value

    private struct Entry {
        let value: Value
        let loadedAt: Date
    }

    @ObservationIgnored private let lifetime: TimeInterval
    @ObservationIgnored private let maxEntries: Int
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var inFlight: [Key: (token: UInt64, task: Task<Value, Error>)] = [:]
    @ObservationIgnored private var nextTaskToken: UInt64 = 0
    private var entries: [Key: Entry] = [:]
    private var generation = 0

    init(
        lifetime: TimeInterval,
        maxEntries: Int = 64,
        now: @escaping () -> Date = Date.init
    ) {
        self.lifetime = lifetime
        self.maxEntries = max(1, maxEntries)
        self.now = now
    }

    func value(for key: Key) -> Value? {
        guard let entry = entries[key], isFresh(entry, at: now()) else { return nil }
        return entry.value
    }

    func latest(where predicate: (Key) -> Bool) -> Value? {
        let currentDate = now()
        return entries
            .filter { key, entry in
                predicate(key) && isFresh(entry, at: currentDate)
            }
            .max { $0.value.loadedAt < $1.value.loadedAt }?
            .value.value
    }

    func load(for key: Key, loader: @escaping Loader) async throws -> Value {
        if let cached = value(for: key) { return cached }
        return try await request(for: key, loader: loader)
    }

    func refresh(for key: Key, loader: @escaping Loader) async throws -> Value {
        if let stale = inFlight.removeValue(forKey: key) {
            stale.task.cancel()
        }
        entries.removeValue(forKey: key)
        return try await request(for: key, loader: loader)
    }

    func update(for key: Key, value: Value) {
        let currentDate = now()
        entries[key] = Entry(value: value, loadedAt: currentDate)
        evictIfNeeded(at: currentDate)
    }

    func removeAll() {
        generation &+= 1
        inFlight.values.forEach { $0.task.cancel() }
        inFlight.removeAll()
        entries.removeAll()
    }

    private func request(for key: Key, loader: @escaping Loader) async throws -> Value {
        if let existing = inFlight[key] {
            let requestGeneration = generation
            let value = try await existing.task.value
            guard generation == requestGeneration else { throw CancellationError() }
            return value
        }

        let startDate = now()
        removeExpiredEntries(at: startDate)
        let requestGeneration = generation
        nextTaskToken &+= 1
        let token = nextTaskToken
        let task = Task { try await loader(key) }
        inFlight[key] = (token, task)
        defer {
            if generation == requestGeneration, inFlight[key]?.token == token {
                inFlight[key] = nil
            }
        }

        let value = try await task.value
        guard generation == requestGeneration,
              inFlight[key]?.token == token else { throw CancellationError() }
        let completedDate = now()
        entries[key] = Entry(value: value, loadedAt: completedDate)
        evictIfNeeded(at: completedDate)
        return value
    }

    private func isFresh(_ entry: Entry, at date: Date) -> Bool {
        date.timeIntervalSince(entry.loadedAt) < lifetime
    }

    private func removeExpiredEntries(at date: Date) {
        entries = entries.filter { isFresh($0.value, at: date) }
    }

    private func evictIfNeeded(at date: Date) {
        guard entries.count > maxEntries else { return }
        removeExpiredEntries(at: date)
        while entries.count > maxEntries,
              let oldestKey = entries.min(by: { $0.value.loadedAt < $1.value.loadedAt })?.key {
            entries.removeValue(forKey: oldestKey)
        }
    }
}

@MainActor
@Observable
final class ContentStore {
    struct PlaylistKey: Hashable {
        let playlistID: Int
        let userID: Int?
        let revision: Int
    }

    struct DailySongsKey: Hashable {
        let userID: Int
        let day: Int

        static func current(
            userID: Int,
            now: Date = .now,
            calendar: Calendar = .current
        ) -> Self {
            Self(
                userID: userID,
                day: Int(calendar.startOfDay(for: now).timeIntervalSince1970)
            )
        }
    }

    struct PlayRecordsKey: Hashable {
        let userID: Int
        let weekOnly: Bool?
    }

    struct ArtistDetailContent {
        let response: NeteaseAPI.ArtistResponse
        let albums: [AlbumSummary]
        let mvs: [MVSummary]
        let similarArtists: [ArtistSummary]
    }

    struct MVDetailContent {
        let detail: MVSummary
        let relatedMVs: [MVSummary]
    }

    let playlists = ContentCache<PlaylistKey, PlaylistDetail>(lifetime: 5 * 60)
    let albums = ContentCache<Int, AlbumDetailResponse>(lifetime: 10 * 60)
    let artists = ContentCache<Int, ArtistDetailContent>(lifetime: 10 * 60)
    let mvs = ContentCache<Int, MVDetailContent>(lifetime: 10 * 60)
    let dailySongs = ContentCache<DailySongsKey, [Track]>(lifetime: 24 * 60 * 60)
    let playRecords = ContentCache<PlayRecordsKey, [PlayRecordItem]>(lifetime: 2 * 60)
    let cloudMusic = ContentCache<Int, NeteaseAPI.CloudResponse>(lifetime: 2 * 60)

    func removeAll() {
        playlists.removeAll()
        albums.removeAll()
        artists.removeAll()
        mvs.removeAll()
        dailySongs.removeAll()
        playRecords.removeAll()
        cloudMusic.removeAll()
    }
}

import AVFoundation
import MediaPlayer
import Observation
import os.log
import UIKit

enum PlaySource: Codable, Hashable {
    case playlist(Int)
    case intelligence(Int)
    case album(Int)
    case artist(Int)
    case daily
    case newSongs
    case recent
    case cloud
    case search
    case personalFM
    case none

    var sourceID: Int {
        switch self {
        case .playlist(let id), .intelligence(let id), .album(let id), .artist(let id): id
        default: 0
        }
    }

    var playlistID: Int? {
        guard case .playlist(let id) = self else { return nil }
        return id
    }

    var playbackCollectionOrigin: PlaybackCollectionOrigin {
        switch self {
        case .playlist(let id): .playlist(id)
        case .intelligence(let id): .intelligence(id)
        case .album(let id): .album(id)
        case .artist(let id): .artist(id)
        case .daily: .daily
        case .newSongs: .newSongs
        case .recent: .recent
        case .cloud: .cloud
        case .search: .search
        case .personalFM: .personalFM
        case .none: .none
        }
    }
}

@MainActor
@Observable
final class PlayerService {
    static let shared = PlayerService()
    private static let log = Logger(subsystem: "com.svend.sonimbus", category: "Player")

    private(set) var queue: [Track] = []
    private(set) var recentTracks: [Track] = []
    private(set) var currentTrack: Track?
    private(set) var currentIndex = -1
    private(set) var source: PlaySource = .none
    private(set) var isPlaying = false {
        didSet {
            updateIdleTimer()
            updateRemoteCommandAvailability()
        }
    }
    private(set) var isBuffering = false {
        didSet { updateRemoteCommandAvailability() }
    }
    private(set) var isLoadingPersonalFM = false {
        didSet {
            updateIdleTimer()
            updateRemoteCommandAvailability()
        }
    }
    private(set) var isLoadingIntelligence = false
    private(set) var duration: TimeInterval = 0
    private(set) var lyrics: ParsedLyrics? {
        didSet { updateActiveLyricIndex() }
    }
    private(set) var activeLyricIndex: Int?
    private(set) var isLoadingLyrics = false
    private(set) var lyricsErrorMessage: String?
    private(set) var servedQuality: String?
    private(set) var alternativeSource: String?
    private(set) var isTrial = false
    private(set) var shuffleEnabled = false
    private(set) var repeatMode: RepeatMode = .off
    private(set) var preferredQuality: AudioQuality = .lossless
    private(set) var showsTranslatedLyrics = true
    private(set) var enablesAlternativeSources = true
    var progress: TimeInterval = 0 {
        didSet { updateActiveLyricIndex() }
    }

    var canGoPrevious: Bool { currentTrack != nil && source != .personalFM }
    var canGoNext: Bool {
        guard currentTrack != nil else { return false }
        if source == .personalFM { return true }
        return PlaybackQueuePolicy.nextIndex(
            after: currentIndex,
            count: activeQueue.count,
            repeatMode: repeatMode
        ) != nil
    }
    var playbackQueue: [Track] {
        if source == .personalFM {
            return currentTrack.map { [$0] } ?? []
        }
        return activeQueue
    }

    private let engine = AVPlayer()
    private var shuffledQueue: [Track] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var resolveGeneration = 0
    private var lyricsGeneration = 0
    private var fmGeneration = 0
    private var playRequestGeneration = 0
    private var intelligenceTask: Task<Void, Never>?
    private var intelligenceReturnState: IntelligenceReturnState?

    private struct IntelligenceReturnState: Codable {
        let tracks: [Track]
        let shuffledTracks: [Track]
        let source: PlaySource
        let shuffle: Bool
    }
    private var fmUpcoming: [Track] = []
    private var fmPrefetchTask: Task<Void, Never>?
    private var scrobbled = false
    private var startScrobbled = false
    private var consecutiveFailures = 0
    private var wasPlayingBeforeInterruption = false
    private var isResolvingURL = false {
        didSet {
            updateIdleTimer()
            updateRemoteCommandAvailability()
        }
    }
    private var didReachEnd = false
    private var attemptedAlternativeSources = Set<String>()
    private var attemptedOfficialRecovery = false
    private var cdnPolicy = PlaybackCDNPolicy()
    private var pendingPlaybackSeek: TimeInterval?
    private var nowPlayingArtworkTrackID: Int?
    private var nowPlayingArtworkTask: Task<Void, Never>?
    private let persistenceQueue = DispatchQueue(label: "com.svend.sonimbus.player-state", qos: .utility)

    private var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    private func updateActiveLyricIndex() {
        let next = lyrics?.activeIndex(at: progress)
        if activeLyricIndex != next {
            activeLyricIndex = next
        }
    }

    private func clearCurrentPlayerItem() {
        itemStatusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        engine.pause()
        engine.replaceCurrentItem(with: nil)
    }

    private func updateIdleTimer() {
        let shouldDisableTimer = PlaybackIdlePolicy.shouldDisableTimer(
            isPlaying: isPlaying,
            isPreparingPlayback: isResolvingURL || isLoadingPersonalFM
        )
        guard UIApplication.shared.isIdleTimerDisabled != shouldDisableTimer else { return }
        UIApplication.shared.isIdleTimerDisabled = shouldDisableTimer
    }

    private init() {
        engine.actionAtItemEnd = .pause
        repeatMode = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init(rawValue:)) ?? .off
        shuffleEnabled = UserDefaults.standard.bool(forKey: "player.shuffle")
        preferredQuality = UserDefaults.standard.string(forKey: "player.quality")
            .flatMap(AudioQuality.init(rawValue:)) ?? .lossless
        showsTranslatedLyrics = UserDefaults.standard.object(forKey: "lyrics.showTranslations") as? Bool ?? true
        enablesAlternativeSources = UserDefaults.standard.object(forKey: "player.alternativeSources") as? Bool ?? true

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            Self.log.error("Audio session setup failed: \(error.localizedDescription)")
        }

        timeObserver = engine.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self, time.seconds.isFinite else { return }
                guard self.engine.currentItem?.status == .readyToPlay, self.pendingPlaybackSeek == nil else { return }
                self.progress = max(0, time.seconds)
                if self.engine.timeControlStatus == .playing { self.consecutiveFailures = 0 }
                if self.engine.timeControlStatus == .playing,
                   !self.startScrobbled, let track = self.currentTrack {
                    self.startScrobbled = true
                    let sourceID = self.source.sourceID
                    Task { await NeteaseAPI.scrobbleStart(trackID: track.id, sourceID: sourceID) }
                }
                self.updateNowPlayingProgress()
                let threshold = min(30, max(5, self.duration / 2))
                if !self.scrobbled, self.progress >= threshold {
                    self.scrobbleIfNeeded(completed: false)
                }
            }
        }

        statusObservation = engine.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self else { return }
                self.isBuffering = self.isResolvingURL
                    || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                self.updateNowPlayingProgress()
            }
        }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in self?.handleAudioInterruption(notification) }
        }

        configureRemoteCommands()
        restoreState()
#if DEBUG
        installUITestFixtureIfNeeded()
#endif
    }

    func play(_ tracks: [Track], source: PlaySource, startingAt track: Track? = nil) {
        let uniqueTracks = PlaybackQueuePolicy.deduplicated(visibleTracks(tracks))
        guard !uniqueTracks.isEmpty else { return }
        if case .intelligence = source {} else { intelligenceReturnState = nil }
        consecutiveFailures = 0
        queue = uniqueTracks
        self.source = source
        let first = track.flatMap { requested in
            uniqueTracks.first(where: { $0.id == requested.id })
        } ?? uniqueTracks[0]
        if shuffleEnabled {
            shuffledQueue = [first] + uniqueTracks.filter { $0.id != first.id }.shuffled()
            currentIndex = 0
        } else {
            currentIndex = uniqueTracks.firstIndex(where: { $0.id == first.id }) ?? 0
        }
        start(activeQueue[currentIndex])
    }

    func playShuffled(_ tracks: [Track], source: PlaySource) {
        let uniqueTracks = PlaybackQueuePolicy.deduplicated(visibleTracks(tracks))
        guard let startingTrack = uniqueTracks.randomElement() else { return }
        if !shuffleEnabled {
            shuffleEnabled = true
            UserDefaults.standard.set(true, forKey: "player.shuffle")
        }
        play(uniqueTracks, source: source, startingAt: startingTrack)
    }

    func playTrack(_ track: Track, source: PlaySource = .none) {
        guard isTrackVisible(track) else {
            ToastCenter.shared.show("请先在设置中开启歌曲解锁")
            return
        }
        consecutiveFailures = 0
        if let index = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = index
            start(track)
        } else {
            play([track], source: source)
        }
    }

    func playNext(_ track: Track) {
        guard isTrackVisible(track) else {
            ToastCenter.shared.show("请先在设置中开启歌曲解锁")
            return
        }
        guard let currentTrack else {
            play([track], source: .none)
            return
        }
        guard currentTrack.id != track.id else {
            ToastCenter.shared.show("这首歌正在播放")
            return
        }

        if shuffleEnabled {
            if !queue.contains(where: { $0.id == track.id }) { queue.append(track) }
            shuffledQueue.removeAll { $0.id == track.id }
            let index = shuffledQueue.firstIndex(where: { $0.id == currentTrack.id }) ?? currentIndex
            shuffledQueue.insert(track, at: min(index + 1, shuffledQueue.count))
            currentIndex = index
        } else {
            queue.removeAll { $0.id == track.id }
            let index = queue.firstIndex(where: { $0.id == currentTrack.id }) ?? currentIndex
            queue.insert(track, at: min(index + 1, queue.count))
            currentIndex = index
        }
        persistState()
        updateNowPlayingQueueContext()
        ToastCenter.shared.show("《\(track.name)》将在下一首播放")
    }

    func addToQueue(_ track: Track) {
        guard isTrackVisible(track) else {
            ToastCenter.shared.show("请先在设置中开启歌曲解锁")
            return
        }
        guard currentTrack != nil else {
            play([track], source: .none)
            return
        }
        guard !queue.contains(where: { $0.id == track.id }) else {
            ToastCenter.shared.show("《\(track.name)》已在播放队列中")
            return
        }
        queue.append(track)
        if shuffleEnabled { shuffledQueue.append(track) }
        persistState()
        updateNowPlayingQueueContext()
        ToastCenter.shared.show("《\(track.name)》已添加到队列末尾")
    }

    func removeFromQueue(_ track: Track) {
        guard let currentTrack, currentTrack.id != track.id else {
            ToastCenter.shared.show("正在播放的歌曲不能从队列移除")
            return
        }
        let previousCount = queue.count
        queue.removeAll { $0.id == track.id }
        shuffledQueue.removeAll { $0.id == track.id }
        guard queue.count != previousCount else { return }
        currentIndex = activeQueue.firstIndex(where: { $0.id == currentTrack.id }) ?? 0
        persistState()
        updateNowPlayingQueueContext()
        ToastCenter.shared.show("已从播放队列移除《\(track.name)》")
    }

    func clearRecentTracks() {
        recentTracks = []
        persistState()
    }

    func clearForAccountChange() {
        intelligenceTask?.cancel()
        intelligenceTask = nil
        isLoadingIntelligence = false
        intelligenceReturnState = nil
        resolveGeneration += 1
        lyricsGeneration += 1
        fmGeneration += 1
        playRequestGeneration += 1
        fmPrefetchTask?.cancel()
        fmPrefetchTask = nil
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        nowPlayingArtworkTrackID = nil
        clearCurrentPlayerItem()
        queue = []
        shuffledQueue = []
        fmUpcoming = []
        recentTracks = []
        currentTrack = nil
        currentIndex = -1
        source = .none
        isPlaying = false
        isBuffering = false
        isLoadingPersonalFM = false
        duration = 0
        progress = 0
        lyrics = nil
        isLoadingLyrics = false
        lyricsErrorMessage = nil
        servedQuality = nil
        alternativeSource = nil
        isTrial = false
        attemptedAlternativeSources.removeAll()
        attemptedOfficialRecovery = false
        pendingPlaybackSeek = nil
        isResolvingURL = false
        didReachEnd = false
        scrobbled = false
        startScrobbled = false
        consecutiveFailures = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        updateRemoteCommandAvailability()
        persistState()
    }

    func startPersonalFM() {
        intelligenceTask?.cancel()
        isLoadingIntelligence = false
        intelligenceReturnState = nil
        scrobbleIfNeeded(completed: false)
        ToastCenter.shared.show("正在为你挑选私人 FM…")
        consecutiveFailures = 0
        resolveGeneration += 1
        lyricsGeneration += 1
        fmGeneration += 1
        playRequestGeneration += 1
        fmPrefetchTask?.cancel()
        fmPrefetchTask = nil
        let generation = fmGeneration

        clearCurrentPlayerItem()
        source = .personalFM
        queue = []
        shuffledQueue = []
        fmUpcoming = []
        currentTrack = nil
        currentIndex = -1
        progress = 0
        duration = 0
        lyrics = nil
        isLoadingLyrics = false
        lyricsErrorMessage = nil
        servedQuality = nil
        alternativeSource = nil
        isTrial = false
        attemptedAlternativeSources.removeAll()
        attemptedOfficialRecovery = false
        pendingPlaybackSeek = nil
        isPlaying = false
        isResolvingURL = false
        isBuffering = true
        isLoadingPersonalFM = true
        didReachEnd = false
        updateNowPlayingMetadata()
        persistState()

        Task { await advanceFM(generation: generation, showsError: true) }
    }

    func startIntelligence(
        from track: Track,
        playlistID: Int,
        returnTracks: [Track]? = nil,
        onStarted: (() -> Void)? = nil
    ) {
        intelligenceTask?.cancel()
        playRequestGeneration += 1
        let requestGeneration = playRequestGeneration
        let returnState = IntelligenceReturnState(
            tracks: returnTracks ?? queue,
            shuffledTracks: returnTracks == nil ? shuffledQueue : [],
            source: returnTracks == nil ? source : .playlist(playlistID),
            shuffle: shuffleEnabled
        )
        isLoadingIntelligence = true
        ToastCenter.shared.show("正在生成心动歌单…")
        intelligenceTask = Task {
            defer {
                if requestGeneration == playRequestGeneration { isLoadingIntelligence = false }
            }
            do {
                let generated: [Track]
#if DEBUG
                if Self.usesUITestFixture {
                    try await Task.sleep(for: .milliseconds(200))
                    generated = Array(Self.uiTestTracks.reversed())
                } else {
                    generated = try await NeteaseAPI.intelligenceList(songID: track.id, playlistID: playlistID)
                }
#else
                generated = try await NeteaseAPI.intelligenceList(songID: track.id, playlistID: playlistID)
#endif
                guard !Task.isCancelled, requestGeneration == playRequestGeneration else { return }
                var seen = Set<Int>()
                let tracks = generated.filter { seen.insert($0.id).inserted }
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show("暂时没有生成可播放的心动歌曲")
                    return
                }
                intelligenceReturnState = returnState
                isLoadingIntelligence = false
                if currentTrack?.id == track.id, returnTracks == nil {
                    // Switching mode changes upcoming songs without restarting the seed song.
                    replaceQueue(with: [track] + tracks, source: .intelligence(playlistID))
                } else {
                    play(tracks, source: .intelligence(playlistID))
                }
                onStarted?()
                ToastCenter.shared.show("已开启心动模式")
            } catch {
                guard !Task.isCancelled, requestGeneration == playRequestGeneration else { return }
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    var isIntelligenceActive: Bool {
        if case .intelligence = source { return true }
        return false
    }

    /// Restores the previous queue locally while the current song keeps playing.
    func stopIntelligence() {
        intelligenceTask?.cancel()
        intelligenceTask = nil
        playRequestGeneration += 1
        if isLoadingIntelligence {
            isLoadingIntelligence = false
            ToastCenter.shared.show("已取消开启心动模式")
            return
        }
        guard case .intelligence(let playlistID) = source else { return }
        let returnState = intelligenceReturnState
        intelligenceReturnState = nil
        if let saved = returnState {
            shuffleEnabled = saved.shuffle
            UserDefaults.standard.set(saved.shuffle, forKey: "player.shuffle")
            replaceQueue(with: saved.tracks, source: saved.source, persists: false)
            if saved.shuffle, !saved.shuffledTracks.isEmpty, let current = currentTrack {
                let validIDs = Set(queue.map(\.id))
                shuffledQueue = PlaybackQueuePolicy.deduplicated(saved.shuffledTracks.filter { validIDs.contains($0.id) })
                let restoredIDs = Set(shuffledQueue.map(\.id))
                if !restoredIDs.contains(current.id) { shuffledQueue.insert(current, at: 0) }
                shuffledQueue += queue.filter { $0.id != current.id && !restoredIDs.contains($0.id) }
                currentIndex = shuffledQueue.firstIndex(where: { $0.id == current.id }) ?? 0
            }
        } else {
            // Older saved sessions have no return queue. Exit immediately using
            // the available songs instead of blocking on a full playlist fetch.
            replaceQueue(with: queue, source: .playlist(playlistID), persists: false)
        }
        persistState()
        updateNowPlayingQueueContext()
        updateRemoteCommandAvailability()
        ToastCenter.shared.show("已退出心动模式")
    }

    private func replaceQueue(with tracks: [Track], source: PlaySource, persists: Bool = true) {
        guard let currentTrack else {
            play(tracks, source: source)
            return
        }
        var uniqueTracks = PlaybackQueuePolicy.deduplicated(visibleTracks(tracks))
        if !uniqueTracks.contains(where: { $0.id == currentTrack.id }) {
            uniqueTracks.insert(currentTrack, at: 0)
        }
        queue = uniqueTracks
        self.source = source
        if shuffleEnabled {
            shuffledQueue = [currentTrack] + uniqueTracks.filter { $0.id != currentTrack.id }.shuffled()
            currentIndex = 0
        } else {
            currentIndex = uniqueTracks.firstIndex(where: { $0.id == currentTrack.id }) ?? 0
        }
        if persists { persistState() }
        updateNowPlayingQueueContext()
        updateRemoteCommandAvailability()
    }

    func dislikeCurrentFM() {
        guard source == .personalFM, let track = currentTrack else { return }
        let generation = fmGeneration
        Task {
            await advanceFM(generation: generation, showsError: true)
            try? await NeteaseAPI.fmTrash(id: track.id)
            ToastCenter.shared.show("已减少推荐《\(track.name)》")
        }
    }

    func togglePlayPause() {
        guard let track = currentTrack else { return }
        if isBuffering {
            pause()
            return
        }
        if isPlaying {
            engine.pause()
            isPlaying = false
        } else if engine.currentItem == nil || didReachEnd {
            start(track, at: didReachEnd ? 0 : progress)
        } else {
            engine.play()
            isPlaying = true
        }
        updateNowPlayingProgress()
    }

    func pause() {
        if isResolvingURL {
            resolveGeneration += 1
            isResolvingURL = false
            isBuffering = false
        }
        engine.pause()
        isPlaying = false
        isBuffering = false
        updateNowPlayingProgress()
        persistState()
    }

    func next() {
        consecutiveFailures = 0
        advanceToNext(userInitiated: true)
    }

    private func advanceToNext(userInitiated: Bool) {
        if source == .personalFM {
            let generation = fmGeneration
            Task { await advanceFM(generation: generation, showsError: userInitiated) }
            return
        }
        guard !activeQueue.isEmpty else { return }
        guard let nextIndex = PlaybackQueuePolicy.nextIndex(
            after: currentIndex,
            count: activeQueue.count,
            repeatMode: repeatMode
        ) else {
            if userInitiated {
                ToastCenter.shared.show("已经是队列末尾")
            } else {
                engine.pause()
                isPlaying = false
                isBuffering = false
                didReachEnd = true
                updateNowPlayingProgress()
                persistState()
            }
            return
        }
        currentIndex = nextIndex
        start(activeQueue[nextIndex])
    }

    func previous(restartCurrent: Bool = true) {
        guard source != .personalFM else { return }
        consecutiveFailures = 0
        if restartCurrent, progress > 4 {
            seek(to: 0)
            return
        }
        guard !activeQueue.isEmpty else { return }
        var previousIndex = currentIndex - 1
        if previousIndex < 0 {
            guard repeatMode == .all else {
                seek(to: 0)
                return
            }
            previousIndex = activeQueue.count - 1
        }
        currentIndex = previousIndex
        start(activeQueue[previousIndex])
    }

    func seek(to seconds: TimeInterval) {
        let target = min(max(0, seconds), max(duration, 0))
        progress = target
        if target <= 0 || target < max(duration - 0.5, 0) {
            didReachEnd = false
        }
        if engine.currentItem?.status == .readyToPlay {
            pendingPlaybackSeek = nil
            engine.seek(
                to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
        } else if engine.currentItem != nil {
            pendingPlaybackSeek = target
        }
        updateNowPlayingProgress()
        persistState()
    }

    func seek(by delta: TimeInterval) {
        seek(to: progress + delta)
    }

    func toggleShuffle() {
        guard source != .personalFM else { return }
        shuffleEnabled.toggle()
        UserDefaults.standard.set(shuffleEnabled, forKey: "player.shuffle")
        guard let track = currentTrack else { return }
        if shuffleEnabled {
            shuffledQueue = [track] + queue.filter { $0.id != track.id }.shuffled()
            currentIndex = 0
        } else {
            currentIndex = queue.firstIndex(where: { $0.id == track.id }) ?? 0
        }
        persistState()
        updateNowPlayingQueueContext()
    }

    func cycleRepeat() {
        guard source != .personalFM else { return }
        setRepeatMode(repeatMode.next)
    }

    func setPreferredQuality(_ quality: AudioQuality) {
        preferredQuality = quality
        UserDefaults.standard.set(quality.rawValue, forKey: "player.quality")
        ToastCenter.shared.show("音质已设为\(quality.displayName)，下一首生效")
    }

    func setShowsTranslatedLyrics(_ shows: Bool) {
        showsTranslatedLyrics = shows
        UserDefaults.standard.set(shows, forKey: "lyrics.showTranslations")
    }

    func setEnablesAlternativeSources(_ enabled: Bool) {
        enablesAlternativeSources = enabled
        UserDefaults.standard.set(enabled, forKey: "player.alternativeSources")
        if !enabled {
            pruneUnavailableTracksFromQueue()
        }
        ToastCenter.shared.show(
            enabled ? "已开启歌曲解锁" : "已关闭歌曲解锁，后续不再尝试第三方音源"
        )
    }

    func visibleTracks(_ tracks: [Track]) -> [Track] {
        SongUnlockPolicy.visibleTracks(tracks, isEnabled: enablesAlternativeSources)
    }

    private func isTrackVisible(_ track: Track) -> Bool {
        enablesAlternativeSources || !track.isPlaybackUnavailable
    }

    private func pruneUnavailableTracksFromQueue() {
        defer { updateNowPlayingQueueContext() }
        let currentID = currentTrack?.id
        let shouldKeep: (Track) -> Bool = { track in
            track.id == currentID || !track.isPlaybackUnavailable
        }
        queue = queue.filter(shouldKeep)
        shuffledQueue = shuffledQueue.filter(shouldKeep)
        fmUpcoming = fmUpcoming.filter { !$0.isPlaybackUnavailable }
        guard source != .personalFM else {
            persistState()
            return
        }
        if let currentID {
            currentIndex = activeQueue.firstIndex(where: { $0.id == currentID }) ?? 0
        } else {
            currentIndex = -1
        }
        persistState()
    }

    func retryLyrics() {
        guard let track = currentTrack, !isLoadingLyrics else { return }
        lyrics = nil
        isLoadingLyrics = true
        lyricsErrorMessage = nil
        lyricsGeneration += 1
        let generation = lyricsGeneration
        Task { await loadLyrics(track, generation: generation) }
    }

    func saveState() {
        scrobbleIfNeeded(completed: false)
        persistState(synchronous: true)
    }

    private func start(_ track: Track, at position: TimeInterval = 0) {
        playRequestGeneration += 1
        isLoadingIntelligence = false
        if source != .personalFM {
            fmGeneration += 1
            fmUpcoming = []
            fmPrefetchTask?.cancel()
            fmPrefetchTask = nil
            isLoadingPersonalFM = false
        }
        scrobbleIfNeeded(completed: false)
        clearCurrentPlayerItem()
        currentTrack = track
        progress = min(max(0, position), max(track.duration, 0))
        duration = track.duration
        lyrics = nil
        isLoadingLyrics = true
        lyricsErrorMessage = nil
        servedQuality = nil
        alternativeSource = nil
        isTrial = false
        attemptedAlternativeSources.removeAll()
        attemptedOfficialRecovery = false
        pendingPlaybackSeek = nil
        didReachEnd = false
        scrobbled = false
        startScrobbled = false
        isPlaying = false
        isResolvingURL = true
        isBuffering = true
        resolveGeneration += 1
        let playbackGeneration = resolveGeneration
        lyricsGeneration += 1
        let lyricGeneration = lyricsGeneration
        updateNowPlayingMetadata()
        persistState()

#if DEBUG
        if Self.usesUITestFixture {
            recordRecent(track)
            isLoadingLyrics = false
            isResolvingURL = false
            isBuffering = false
            isPlaying = true
            persistState()
            updateNowPlayingMetadata()
            return
        }
#endif

        Task { await resolveAndPlay(track, generation: playbackGeneration, startingAt: progress) }
        Task { await loadLyrics(track, generation: lyricGeneration) }
    }

    private func resolveAndPlay(_ track: Track, generation: Int, startingAt position: TimeInterval) async {
        var result: SongURLData?
        var receivedResponse = false
        var requestError: Error?
        for quality in preferredQuality.fallbackLevels {
            guard generation == resolveGeneration else { return }
            do {
                let candidate = try await NeteaseAPI.songURLsRetrying(ids: [track.id], level: quality.rawValue).first
                receivedResponse = true
                result = candidate
                if candidate?.url != nil { break }
            } catch {
                requestError = error
                // Lower qualities use the same endpoint. Retrying every level after
                // a transport/API failure only multiplies the timeout; quality
                // fallback remains active for successful responses with no URL.
                break
            }
        }
        var url = result?.url.flatMap {
            URL(string: $0.replacingOccurrences(of: "http://", with: "https://"))
        }
        guard generation == resolveGeneration else { return }
        var resolvedAlternative: UnblockService.Resolved?
        if enablesAlternativeSources, url == nil || result?.freeTrialInfo != nil {
            resolvedAlternative = await UnblockService.resolve(
                track,
                excludingSources: attemptedAlternativeSources
            )
            if enablesAlternativeSources, let resolvedAlternative {
                attemptedAlternativeSources.insert(resolvedAlternative.source)
                url = resolvedAlternative.url
            } else {
                resolvedAlternative = nil
            }
        }
        guard generation == resolveGeneration else { return }
        guard let url else {
            if !receivedResponse, let requestError {
                isPlaying = false
                isResolvingURL = false
                isBuffering = false
                ToastCenter.shared.show("无法获取播放地址：\(requestError.localizedDescription)")
                return
            }
            handleUnavailableTrack(track, serviceCode: result?.code)
            return
        }

        recordRecent(track)
        persistState()
        alternativeSource = resolvedAlternative?.source
        servedQuality = resolvedAlternative == nil ? result?.level : nil
        isTrial = resolvedAlternative == nil && result?.freeTrialInfo != nil
        if resolvedAlternative != nil {
            duration = track.duration
        } else if let milliseconds = result?.time, milliseconds > 0 {
            duration = TimeInterval(milliseconds) / 1_000
        }

        await beginPlayback(
            url: url,
            track: track,
            generation: generation,
            startingAt: position
        )
    }

    private func beginPlayback(
        url: URL,
        track: Track,
        generation: Int,
        startingAt position: TimeInterval
    ) async {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id else { return }
        let playbackURL = alternativeSource == nil ? cdnPolicy.preferred(url) : url
        let item = AVPlayerItem(url: playbackURL)
        pendingPlaybackSeek = position > 0 ? position : nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleEnded() }
        }
        engine.replaceCurrentItem(with: item)
        isPlaying = true
        isResolvingURL = false
        isBuffering = true
        var didHandleReady = false
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, generation == self.resolveGeneration,
                      self.engine.currentItem === item else { return }
                if item.status == .failed {
                    self.handleFailedItem(item, url: playbackURL, track: track, generation: generation)
                } else if item.status == .readyToPlay, !didHandleReady {
                    didHandleReady = true
                    self.cdnPolicy.markReachable(playbackURL)
                    if let targetSeek = self.pendingPlaybackSeek, targetSeek > 0 {
                        await self.engine.seek(
                            to: CMTime(seconds: min(targetSeek, self.duration), preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero
                        )
                    }
                    guard generation == self.resolveGeneration,
                          self.engine.currentItem === item else { return }
                    self.pendingPlaybackSeek = nil
                    guard self.isPlaying else { return }
                    self.engine.play()
                    self.updateNowPlayingMetadata()
                }
            }
        }
        if position == 0 { engine.play() }
        updateNowPlayingMetadata()
    }

    private func handleFailedItem(_ item: AVPlayerItem, url: URL, track: Track, generation: Int) {
        guard generation == resolveGeneration,
              engine.currentItem === item,
              currentTrack?.id == track.id else { return }
        clearCurrentPlayerItem()
        resolveGeneration += 1
        let retryGeneration = resolveGeneration
        guard isPlaying else {
            isResolvingURL = false
            isBuffering = false
            return
        }
        let twin = alternativeSource == nil
            ? item.error.flatMap { cdnPolicy.failover(from: url, error: $0) }
            : nil
        if alternativeSource == nil, !attemptedOfficialRecovery {
            attemptedOfficialRecovery = true
            let resumeAt = progress
            isPlaying = false
            isResolvingURL = true
            isBuffering = true
            Task {
                if let twin {
                    await beginPlayback(url: twin, track: track, generation: retryGeneration, startingAt: resumeAt)
                } else {
                    await resolveAndPlay(track, generation: retryGeneration, startingAt: resumeAt)
                }
            }
            return
        }
        guard enablesAlternativeSources else {
            handleUnavailableTrack(track)
            return
        }
        isPlaying = false
        isResolvingURL = true
        isBuffering = true
        ToastCenter.shared.show(
            alternativeSource == nil
                ? "原播放地址不可用，正在尝试补全音源…"
                : "当前补全音源不可用，正在尝试其他来源…"
        )
        Task {
            await retryWithAlternativeSource(
                track,
                generation: retryGeneration,
                startingAt: progress
            )
        }
    }

    private func retryWithAlternativeSource(
        _ track: Track,
        generation: Int,
        startingAt position: TimeInterval
    ) async {
        let resolved = await UnblockService.resolve(
            track,
            excludingSources: attemptedAlternativeSources
        )
        guard generation == resolveGeneration,
              currentTrack?.id == track.id else { return }
        guard enablesAlternativeSources else {
            handleUnavailableTrack(track)
            return
        }
        guard let resolved else {
            handleUnavailableTrack(track)
            return
        }
        attemptedAlternativeSources.insert(resolved.source)
        alternativeSource = resolved.source
        servedQuality = nil
        isTrial = false
        recordRecent(track)
        persistState()
        await beginPlayback(
            url: resolved.url,
            track: track,
            generation: generation,
            startingAt: position
        )
    }

    private func handleUnavailableTrack(_ track: Track, serviceCode: Int? = nil) {
        isPlaying = false
        isResolvingURL = false
        isBuffering = false
        consecutiveFailures += 1
        let canTryNext = consecutiveFailures < 5 && (
            source == .personalFM
                || currentIndex + 1 < activeQueue.count
                || (repeatMode == .all && activeQueue.count > 1)
        )
        let detail: String
        if let serviceCode, serviceCode != 200 {
            detail = "（状态码 \(serviceCode)）"
        } else {
            detail = ""
        }
        ToastCenter.shared.show(
            canTryNext
                ? "《\(track.name)》暂时无法播放\(detail)，正在尝试下一首"
                : "《\(track.name)》暂时无法播放\(detail)，可能受版权、会员或网络限制"
        )
        if canTryNext { advanceToNext(userInitiated: false) }
    }

    private func loadLyrics(_ track: Track, generation: Int) async {
        do {
            let response = try await NeteaseAPI.lyrics(id: track.id)
            guard generation == lyricsGeneration else { return }
            lyrics = LyricsParser.parse(response)
            isLoadingLyrics = false
            lyricsErrorMessage = nil
        } catch {
            guard generation == lyricsGeneration else { return }
            lyrics = nil
            isLoadingLyrics = false
            lyricsErrorMessage = "歌词暂时无法载入"
        }
    }

    private func handleEnded() {
        scrobbleIfNeeded(completed: true)
        if repeatMode == .one, source != .personalFM {
            scrobbled = false
            startScrobbled = false
            seek(to: 0)
            engine.play()
            isPlaying = true
        } else {
            advanceToNext(userInitiated: false)
        }
    }

    private func handleAudioInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            engine.pause()
            isPlaying = false
            updateNowPlayingProgress()
        case .ended:
            let shouldResumePlayback = wasPlayingBeforeInterruption
            wasPlayingBeforeInterruption = false
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            guard shouldResumePlayback, options.contains(.shouldResume) else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            engine.play()
            isPlaying = true
            updateNowPlayingProgress()
        @unknown default:
            break
        }
    }

    private func advanceFM(generation: Int, showsError: Bool) async {
        guard generation == fmGeneration, source == .personalFM else { return }
        if fmUpcoming.isEmpty, let fmPrefetchTask {
            await fmPrefetchTask.value
        }
        guard generation == fmGeneration, source == .personalFM else { return }
        if fmUpcoming.isEmpty {
            do {
                let tracks = try await NeteaseAPI.personalFM()
                guard generation == fmGeneration, source == .personalFM else { return }
                var seen = Set<Int>()
                fmUpcoming = tracks.filter { seen.insert($0.id).inserted }
            } catch {
                guard generation == fmGeneration, source == .personalFM else { return }
                isLoadingPersonalFM = false
                isBuffering = false
                if showsError { ToastCenter.shared.show("私人 FM 暂时不可用") }
                return
            }
        }
        guard generation == fmGeneration, source == .personalFM else { return }
        guard !fmUpcoming.isEmpty else {
            isLoadingPersonalFM = false
            isBuffering = false
            if showsError { ToastCenter.shared.show("私人 FM 暂时没有新推荐") }
            return
        }
        let track = fmUpcoming.removeFirst()
        isLoadingPersonalFM = false
        start(track)
        if fmUpcoming.count < 2, fmPrefetchTask == nil {
            fmPrefetchTask = Task { [weak self] in
                defer {
                    if self?.fmGeneration == generation {
                        self?.fmPrefetchTask = nil
                    }
                }
                guard let self,
                      let more = try? await NeteaseAPI.personalFM(),
                      !Task.isCancelled,
                      generation == self.fmGeneration,
                      self.source == .personalFM else { return }
                var existingIDs = Set(fmUpcoming.map(\.id))
                if let currentID = currentTrack?.id { existingIDs.insert(currentID) }
                fmUpcoming.append(contentsOf: more.filter { existingIDs.insert($0.id).inserted })
            }
        }
    }

    private func configureRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        commands.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        commands.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(to: positionEvent.positionTime) }
            return .success
        }
        commands.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let shuffleEvent = event as? MPChangeShuffleModeCommandEvent else {
                return .commandFailed
            }
            guard shuffleEvent.shuffleType == .off || shuffleEvent.shuffleType == .items else {
                return .commandFailed
            }
            Task { @MainActor in
                guard let self, self.source != .personalFM else { return }
                let shouldShuffle = shuffleEvent.shuffleType == .items
                if self.shuffleEnabled != shouldShuffle { self.toggleShuffle() }
            }
            return .success
        }
        commands.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let repeatEvent = event as? MPChangeRepeatModeCommandEvent else {
                return .commandFailed
            }
            let mode: RepeatMode
            switch repeatEvent.repeatType {
            case .off: mode = .off
            case .one: mode = .one
            case .all: mode = .all
            @unknown default: return .commandFailed
            }
            Task { @MainActor in
                guard let self, self.source != .personalFM else { return }
                self.setRepeatMode(mode)
            }
            return .success
        }
        updateRemoteCommandAvailability()
    }

    private var effectiveNowPlayingRate: Double {
        isPlaying && engine.timeControlStatus == .playing ? 1.0 : 0.0
    }

    private func updateNowPlayingMetadata() {
        guard let track = currentTrack else {
            nowPlayingArtworkTask?.cancel()
            nowPlayingArtworkTask = nil
            nowPlayingArtworkTrackID = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        let existingArtwork = nowPlayingArtworkTrackID == track.id
            ? MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork]
            : nil
        let queueContext = nowPlayingQueueContext(for: track)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPersistentID: NSNumber(value: UInt64(max(track.id, 0))),
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: progress,
            MPNowPlayingInfoPropertyPlaybackRate: effectiveNowPlayingRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: queueContext.index,
            MPNowPlayingInfoPropertyPlaybackQueueCount: queueContext.count,
            MPNowPlayingInfoPropertyExternalContentIdentifier: "netease:song:\(track.id)",
            MPNowPlayingInfoPropertyServiceIdentifier: "com.svend.sonimbus",
        ]
        if let existingArtwork {
            info[MPMediaItemPropertyArtwork] = existingArtwork
        }
        if let collectionIdentifier = nowPlayingCollectionIdentifier {
            info[MPNowPlayingInfoCollectionIdentifier] = collectionIdentifier
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        updateRemoteCommandAvailability()

        guard nowPlayingArtworkTrackID != track.id else { return }
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTrackID = track.id
        guard let url = track.artworkURL else { return }
        let trackID = track.id
        nowPlayingArtworkTask = Task { [weak self] in
            let image: UIImage?
            if let cached = DecodedRemoteImageCache.shared.image(for: url) {
                image = cached
            } else if let data = try? await RemoteImageRepository.shared.data(for: url),
                      !Task.isCancelled {
                image = await Task.detached(priority: .utility) {
                    UIImage(data: data)
                }.value
            } else {
                image = nil
            }
            guard !Task.isCancelled, let self, let image, self.currentTrack?.id == trackID else { return }
            let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            var currentInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? info
            currentInfo[MPMediaItemPropertyArtwork] = artwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = currentInfo
        }
    }

    private func updateNowPlayingProgress() {
        guard currentTrack != nil else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = progress
        info[MPNowPlayingInfoPropertyPlaybackRate] = effectiveNowPlayingRate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingQueueContext() {
        guard let track = currentTrack else {
            updateRemoteCommandAvailability()
            return
        }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        let queueContext = nowPlayingQueueContext(for: track)
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = queueContext.index
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queueContext.count
        if let collectionIdentifier = nowPlayingCollectionIdentifier {
            info[MPNowPlayingInfoCollectionIdentifier] = collectionIdentifier
        } else {
            info.removeValue(forKey: MPNowPlayingInfoCollectionIdentifier)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        updateRemoteCommandAvailability()
    }

    private func nowPlayingQueueContext(for track: Track) -> (index: Int, count: Int) {
        let systemQueue = playbackQueue
        let index = systemQueue.firstIndex(where: { $0.id == track.id }) ?? 0
        return (index, max(systemQueue.count, 1))
    }

    private var nowPlayingCollectionIdentifier: String? {
        switch source {
        case .playlist(let id): "netease:playlist:\(id)"
        case .intelligence(let id): "netease:intelligence:\(id)"
        case .album(let id): "netease:album:\(id)"
        case .artist(let id): "netease:artist:\(id)"
        case .daily: "netease:daily"
        case .newSongs: "netease:new-songs"
        case .recent: "netease:recent"
        case .cloud: "netease:cloud"
        case .search: "netease:search"
        case .personalFM: "netease:personal-fm"
        case .none: nil
        }
    }

    private func setRepeatMode(_ mode: RepeatMode) {
        guard repeatMode != mode else {
            updateRemoteCommandAvailability()
            return
        }
        repeatMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "player.repeat")
        persistState()
        updateNowPlayingQueueContext()
    }

    private func updateRemoteCommandAvailability() {
        let commands = MPRemoteCommandCenter.shared()
        let hasTrack = currentTrack != nil
        let isPreparingPlayback = isResolvingURL || isLoadingPersonalFM || isBuffering
        commands.playCommand.isEnabled = hasTrack && !isPlaying && !isPreparingPlayback
        commands.pauseCommand.isEnabled = hasTrack && (isPlaying || isPreparingPlayback)
        commands.togglePlayPauseCommand.isEnabled = hasTrack
        commands.nextTrackCommand.isEnabled = canGoNext
        commands.previousTrackCommand.isEnabled = canGoPrevious
        commands.changePlaybackPositionCommand.isEnabled = hasTrack && duration > 0

        let supportsQueueModes = hasTrack && source != .personalFM
        commands.changeShuffleModeCommand.isEnabled = supportsQueueModes && playbackQueue.count > 1
        commands.changeShuffleModeCommand.currentShuffleType = shuffleEnabled ? .items : .off
        commands.changeRepeatModeCommand.isEnabled = supportsQueueModes
        switch repeatMode {
        case .off: commands.changeRepeatModeCommand.currentRepeatType = .off
        case .one: commands.changeRepeatModeCommand.currentRepeatType = .one
        case .all: commands.changeRepeatModeCommand.currentRepeatType = .all
        }
    }

    private struct PersistedState: Codable {
        let queue: [Track]
        let shuffledQueue: [Track]?
        let recentTracks: [Track]?
        let currentID: Int?
        let source: PlaySource
        let repeatMode: RepeatMode
        let shuffle: Bool
        let progress: TimeInterval?
        let reachedEnd: Bool?
        let intelligenceReturnState: IntelligenceReturnState?
    }

    private func persistState(synchronous: Bool = false) {
        guard !NeteaseClient.usesUITestFixture else { return }
        let persistedQueue: [Track]
        if source == .personalFM {
            persistedQueue = currentTrack.map { [$0] } ?? []
        } else {
            persistedQueue = queue
        }
        let state = PersistedState(
            queue: Array(persistedQueue.prefix(1_000)),
            shuffledQueue: shuffleEnabled ? Array(shuffledQueue.prefix(1_000)) : nil,
            recentTracks: Array(recentTracks.prefix(40)),
            currentID: currentTrack?.id,
            source: source,
            repeatMode: repeatMode,
            shuffle: shuffleEnabled,
            progress: progress,
            reachedEnd: didReachEnd,
            intelligenceReturnState: intelligenceReturnState
        )
        let fileURL = Self.stateFileURL
        let write: @Sendable () -> Void = {
            guard let data = try? JSONEncoder().encode(state) else { return }
            try? data.write(to: fileURL, options: .atomic)
        }
        if synchronous {
            persistenceQueue.sync(execute: write)
        } else {
            persistenceQueue.async(execute: write)
        }
    }

    private func restoreState() {
        guard !NeteaseClient.usesUITestFixture else { return }
        guard let data = try? Data(contentsOf: Self.stateFileURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else { return }
        recentTracks = Array(PlaybackQueuePolicy.deduplicated(state.recentTracks ?? []).prefix(40))
        guard !state.queue.isEmpty else { return }
        queue = PlaybackQueuePolicy.deduplicated(visibleTracks(state.queue))
        guard !queue.isEmpty else { return }
        source = state.source
        intelligenceReturnState = state.intelligenceReturnState
        repeatMode = state.repeatMode
        shuffleEnabled = state.shuffle
        if shuffleEnabled {
            let restoredShuffle = state.shuffledQueue ?? []
            shuffledQueue = restoredShuffle.count == queue.count
                && Set(restoredShuffle.map(\.id)) == Set(queue.map(\.id))
                ? restoredShuffle
                : queue.shuffled()
        }
        guard let currentID = state.currentID,
              let index = activeQueue.firstIndex(where: { $0.id == currentID }) else { return }
        let restoredTrack = activeQueue[index]
        currentIndex = index
        currentTrack = restoredTrack
        duration = restoredTrack.duration
        progress = min(max(0, state.progress ?? 0), duration)
        didReachEnd = state.reachedEnd ?? false
        isLoadingLyrics = true
        lyricsErrorMessage = nil
        lyricsGeneration += 1
        let restoredLyricsGeneration = lyricsGeneration
        updateNowPlayingMetadata()
        Task { await loadLyrics(restoredTrack, generation: restoredLyricsGeneration) }
    }

    private func recordRecent(_ track: Track) {
        recentTracks.removeAll { $0.id == track.id }
        recentTracks.insert(track, at: 0)
        if recentTracks.count > 40 {
            recentTracks.removeLast(recentTracks.count - 40)
        }
    }

    private func scrobbleIfNeeded(completed: Bool) {
        guard let track = currentTrack, !scrobbled, progress > 1 else { return }
        scrobbled = true
        let seconds = completed ? Int(duration) : Int(progress)
        let sourceID = source.sourceID
        Task.detached {
            await NeteaseAPI.scrobble(trackID: track.id, sourceID: sourceID, seconds: seconds)
        }
    }

    private static var stateFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sonimbus", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("player-state.json")
    }

#if DEBUG
    static var usesUITestFixture: Bool {
        ProcessInfo.processInfo.environment["SONIMBUS_UI_PLAYBACK_FIXTURE"] == "1"
    }

    static let uiTestTracks: [Track] = [
        (3417910003, "祈神怜", 165_000),
        (3420799859, "莫忙", 194_000),
        (3424349862, "颜如玉 2.0", 221_000),
        (1974443812, "测试航线四", 208_000),
        (1901371647, "测试航线五", 183_000),
        (2137885746, "测试航线六", 201_000),
        (2049512697, "测试航线七", 176_000),
        (1985046541, "测试航线八", 232_000),
    ].enumerated().map { offset, fixture in
        Track(
            id: fixture.0,
            name: fixture.1,
            artists: [ArtistRef(id: 12_000 + offset, name: "测试歌手 \(offset + 1)")],
            album: AlbumRef(
                id: 22_000 + offset,
                name: "测试专辑 \(offset + 1)",
                picUrl: nil
            ),
            durationMS: fixture.2
        )
    }

    private func installUITestFixtureIfNeeded() {
        guard Self.usesUITestFixture, let first = Self.uiTestTracks.first else { return }
        resolveGeneration &+= 1
        lyricsGeneration &+= 1
        clearCurrentPlayerItem()
        queue = Self.uiTestTracks
        shuffledQueue = []
        recentTracks = Self.uiTestTracks
        currentTrack = first
        currentIndex = 0
        source = .recent
        progress = 0
        duration = first.duration
        lyrics = nil
        isLoadingLyrics = false
        lyricsErrorMessage = nil
        isPlaying = false
        isResolvingURL = false
        isBuffering = false
        didReachEnd = false
        updateNowPlayingMetadata()
    }
#endif
}

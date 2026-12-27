import Foundation
import AVFoundation
import AppKit
import Combine
import MediaPlayer
import MusicDbParser

/// Playback position, published separately from PlayerModel.
///
/// It changes every 0.5 s while playing. Keeping it out of PlayerModel means
/// only the progress bar and time label re-render on each tick, instead of
/// every view that observes the player (track list, sidebar, browser, ...).
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0

    func reset() {
        if currentTime != 0 { currentTime = 0 }
        if duration != 0 { duration = 0 }
    }
}

enum RepeatMode: String {
    case off, all, one

    var icon: String { self == .one ? "repeat.1" : "repeat" }
    var isActive: Bool { self != .off }

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// A change to the library, for observers that patch their caches
/// instead of rebuilding them (see LibraryBrowserModel).
enum LibraryChange {
    /// The whole library was (re)loaded from disk.
    case reloaded([Track], [Playlist])
    /// A single track's play count / rating / dates changed.
    case updated(Track)
}

/// A track queued with "Play Next". Each entry has its own identity, so the
/// same track can be queued twice and every entry moved or removed on its own.
struct QueueEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let track: Track

    static func == (a: QueueEntry, b: QueueEntry) -> Bool { a.id == b.id }
}

/// One row of the Up Next list.
enum UpNextItem: Identifiable, Equatable {
    /// Added with "Play Next": plays before the list continues; can be reordered.
    case queued(QueueEntry)
    /// Where the list continues (or the repeating track under repeat-one).
    case upcoming(Track, position: Int)

    var id: String {
        switch self {
        case .queued(let entry): return "queued-\(entry.id.uuidString)"
        case .upcoming(let track, let position): return "upcoming-\(position)-\(track.persistentID)"
        }
    }

    var track: Track {
        switch self {
        case .queued(let entry): return entry.track
        case .upcoming(let track, _): return track
        }
    }

    var isQueued: Bool {
        if case .queued = self { return true }
        return false
    }

    static func == (a: UpNextItem, b: UpNextItem) -> Bool { a.id == b.id }
}

/// Manages audio playback and play count / rating synchronization with Apple Music.
@MainActor
final class PlayerModel: ObservableObject {

    // MARK: - Published state

    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false {
        didSet { if isPlaying != oldValue { updateNowPlaying() } }
    }
    @Published private(set) var library: [Track] = []
    @Published private(set) var isLoadingLibrary = false
    @Published var statusMessage = ""
    @Published private(set) var albumArtwork: NSImage?
    /// What plays next, in order: every queued track, then the list
    /// continuation, up to `upNextCount` rows (shuffle/repeat aware).
    @Published private(set) var upNext: [UpNextItem] = []
    static let upNextCount = 10

    /// "Clear Up Next" was used: nothing follows the current track except
    /// tracks queued afterwards; playback stops when they run out. Starting
    /// a track from the list turns normal continuation back on.
    @Published private(set) var stopsAfterCurrent = false

    /// Tracks queued with "Play Next", in the order they'll play. They play
    /// before the list continues; the list then resumes where it left off.
    @Published private(set) var playNextQueue: [QueueEntry] = [] {
        didSet { preloadNext() }
    }

    @Published var volume: Float {
        didSet {
            player.volume = volume
            UserDefaults.standard.set(volume, forKey: DefaultsKey.volume)
        }
    }
    @Published var isShuffling: Bool {
        didSet {
            guard isShuffling != oldValue else { return }
            UserDefaults.standard.set(isShuffling, forKey: DefaultsKey.shuffle)
            rebuildShuffleOrder()
            preloadNext()
        }
    }
    /// Flat or Bass Boost; applied live to the playing track.
    @Published var equalizerPreset: EQPreset {
        didSet {
            guard equalizerPreset != oldValue else { return }
            UserDefaults.standard.set(equalizerPreset.rawValue, forKey: DefaultsKey.equalizer)
            EqualizerControl.shared.set(equalizerPreset)
        }
    }
    @Published var repeatMode: RepeatMode {
        didSet {
            guard repeatMode != oldValue else { return }
            UserDefaults.standard.set(repeatMode.rawValue, forKey: DefaultsKey.repeatMode)
            preloadNext()
        }
    }

    /// Tracks currently displayed in the track list, in display order.
    /// Pushed by LibraryBrowserModel whenever the filter or sort changes;
    /// used for continuous playback and next/previous navigation.
    var playbackQueue: [Track] = [] {
        didSet { queueDidChange(from: oldValue) }
    }

    /// Current position/duration. Observe this directly (not via PlayerModel)
    /// in views that show progress.
    let clock = PlaybackClock()

    /// Fine-grained library changes (see LibraryChange).
    let libraryChanges = PassthroughSubject<LibraryChange, Never>()

    // MARK: - Private

    private enum DefaultsKey {
        static let volume = "volume"
        static let shuffle = "shuffle"
        static let repeatMode = "repeatMode"
        static let equalizer = "equalizerPreset"
        static let libraryPath = "libraryPath"
    }

    /// Where Music keeps its library unless told otherwise.
    static let defaultLibraryPath =
        NSHomeDirectory() + "/Music/Music/Music Library.musiclibrary/Library.musicdb"

    /// One player for the whole session. The next track is queued behind the
    /// current one ahead of time, so track changes are gapless and the volume
    /// setting carries over.
    private let player = AVQueuePlayer()
    /// The item belonging to `currentTrack`; nil once playback ran off the end.
    private var currentItem: AVPlayerItem?
    /// Where the upcoming track comes from.
    private enum NextSource: Equatable {
        case repeatCurrent
        case queue(UUID)
        case list
    }
    /// The track queued in the player behind the current one.
    private var preloaded: (track: Track, item: AVPlayerItem, source: NextSource)?
    /// The last track played from the list: the list continues after it
    /// once the Play Next queue is used up.
    private var listAnchor: Track?
    /// Whether the current track came from the Play Next queue.
    private var currentIsQueued = false
    /// Play order while shuffling (a permutation of the queue).
    private var shuffledQueue: [Track] = []

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var artworkTask: Task<Void, Never>?

    /// The library file in use (saved as a setting; see Settings).
    @Published private(set) var libraryPath: String?
    private var libraryWatcher: LibraryWatcher?
    private var loadGeneration = 0
    /// persistentID → index in `library`.
    private var libraryIndex: [UInt64: Int] = [:]

    /// Rating changes sent to Music.app but not yet confirmed.
    private struct PendingRating {
        var request: Int
        var rating: UInt8
        /// Rating to restore if the change fails (last value Music.app confirmed).
        var confirmed: UInt8
    }
    private var pendingRatings: [UInt64: PendingRating] = [:]
    private var ratingRequestCounter = 0

    // MARK: - Init

    init() {
        let defaults = UserDefaults.standard
        volume = defaults.object(forKey: DefaultsKey.volume) as? Float ?? 0.8
        isShuffling = defaults.bool(forKey: DefaultsKey.shuffle)
        repeatMode = RepeatMode(rawValue: defaults.string(forKey: DefaultsKey.repeatMode) ?? "") ?? .off
        equalizerPreset = EQPreset(rawValue: defaults.string(forKey: DefaultsKey.equalizer) ?? "") ?? .flat
        EqualizerControl.shared.set(equalizerPreset)
        player.volume = volume

        setUpPlayerObservers()
        setUpRemoteCommands()
    }

    private func log(_ message: String) {
        AppLog.shared.write(message)
    }

    // MARK: - Library loading

    /// Load the library chosen last time, or Music's default library.
    func loadSavedLibrary() async {
        guard library.isEmpty, !isLoadingLibrary else { return }
        let saved = UserDefaults.standard.string(forKey: DefaultsKey.libraryPath)
        for path in [saved, Self.defaultLibraryPath].compactMap({ $0 })
        where FileManager.default.fileExists(atPath: path) {
            await loadLibrary(from: path)
            return
        }
        statusMessage = "No music library found. Choose one in Settings (⌘,)"
    }

    /// Use the library at `url`: either a "….musiclibrary" package (as shown
    /// in Finder) or the "Library.musicdb" file inside it. Saved on success.
    func chooseLibrary(at url: URL) async {
        var path = url.path
        if url.pathExtension == "musiclibrary" {
            path = url.appendingPathComponent("Library.musicdb").path
        }
        guard FileManager.default.fileExists(atPath: path) else {
            statusMessage = "No Library.musicdb found in \(url.lastPathComponent)"
            return
        }
        await loadLibrary(from: path)
    }

    /// Parse a library file in the background and make it current.
    /// - Parameter quiet: true for automatic reloads (no status/loading indicator).
    func loadLibrary(from path: String, quiet: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        if !quiet {
            isLoadingLibrary = true
            statusMessage = "Loading library..."
        }

        do {
            // Parsing takes a noticeable fraction of a second: keep it off the main thread.
            let loaded = try await Task.detached(priority: .userInitiated) {
                try MusicDbParser.parseLibrary(fromFileAt: path)
            }.value
            let tracks = loaded.tracks
            guard generation == loadGeneration else { return } // a newer load superseded this one

            if path != libraryPath {
                libraryPath = path
                UserDefaults.standard.set(path, forKey: DefaultsKey.libraryPath)
                watchLibrary(at: path)
            }
            applyLoadedLibrary(tracks, playlists: loaded.playlists)
            if quiet {
                log("[PlayerModel] Library reloaded after external change (\(tracks.count) tracks)")
            } else {
                statusMessage = "\(tracks.count) tracks loaded"
            }
        } catch {
            guard generation == loadGeneration else { return }
            log("[PlayerModel] loadLibrary error: \(error)")
            // A failed automatic reload keeps the current library (e.g. the file
            // was caught mid-write); the next change triggers another attempt.
            if !quiet {
                statusMessage = "Error: \(error.localizedDescription)"
            }
        }

        if generation == loadGeneration {
            isLoadingLibrary = false
        }
    }

    private func applyLoadedLibrary(_ tracks: [Track], playlists: [Playlist]) {
        var tracks = tracks
        var index: [UInt64: Int] = [:]
        index.reserveCapacity(tracks.count)
        for (i, track) in tracks.enumerated() {
            index[track.persistentID] = i
        }
        // Keep ratings that are still on their way to Music.app
        for (id, pending) in pendingRatings {
            if let i = index[id] { tracks[i].rating = pending.rating }
        }

        libraryIndex = index
        library = tracks
        libraryChanges.send(.reloaded(tracks, playlists))

        if let id = currentTrack?.persistentID, let i = index[id] {
            currentTrack = tracks[i]
        }
    }

    /// Reload automatically when Music.app rewrites the library file.
    private func watchLibrary(at path: String) {
        libraryWatcher?.stop()
        libraryWatcher = LibraryWatcher(path: path) { [weak self] in
            guard let self, let current = self.libraryPath else { return }
            Task { await self.loadLibrary(from: current, quiet: true) }
        }
    }

    // MARK: - Playback

    /// Play a track from the list (or library); the list continues after it.
    func play(_ track: Track) {
        listAnchor = track
        currentIsQueued = false
        stopsAfterCurrent = false
        start(track)
    }

    /// Start playing `track` now, replacing whatever is loaded.
    private func start(_ track: Track) {
        guard let url = fileURL(for: track) else { return }

        let item = makeItem(url: url)
        preloaded = nil
        player.removeAllItems()
        player.insert(item, after: nil)
        becomeCurrent(track, item: item)
        player.play()
    }

    /// Make `track` (whose item is already in the player) the current track.
    private func becomeCurrent(_ track: Track, item: AVPlayerItem) {
        // Prefer the library copy: the queue may hold a slightly older value
        currentTrack = libraryIndex[track.persistentID].map { library[$0] } ?? track
        currentItem = item
        clock.reset()
        statusMessage = "Playing: \(track.name)"
        loadArtwork(for: item, trackID: track.persistentID)
        preloadNext()
        updateNowPlaying()
    }

    /// A player item whose audio runs through the equalizer.
    private func makeItem(url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        EqualizerTap.attach(to: item)
        return item
    }

    /// Resolve a track's file URL, reporting a problem in the status message.
    private func fileURL(for track: Track) -> URL? {
        switch resolveFileURL(for: track) {
        case .success(let url):
            return url
        case .failure(let problem):
            statusMessage = problem.description
            return nil
        }
    }

    private struct FileProblem: Error, CustomStringConvertible {
        let description: String
    }

    private func resolveFileURL(for track: Track) -> Result<URL, FileProblem> {
        guard let url = track.fileURL else {
            return .failure(.init(description: "No file path for this track"))
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .failure(.init(description: "File not found: \(url.path)"))
        }
        return .success(url)
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
        } else {
            resume()
        }
    }

    /// Space bar: pause or resume, but only while a track is loaded (playing
    /// or paused). Before anything was played, or after the list ran out,
    /// it does nothing. Returns whether it acted.
    @discardableResult
    func togglePlayPauseIfActive() -> Bool {
        guard currentItem != nil else { return false }
        togglePlayPause()
        return true
    }

    /// Continue playback, or restart the current track if it already finished.
    private func resume() {
        if currentItem == nil {
            if let track = currentTrack { play(track) }
        } else {
            player.play()
        }
    }

    func seek(to time: TimeInterval) {
        guard currentItem != nil else { return }
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        clock.currentTime = time
        updateNowPlaying()
    }

    /// Next button: the first queued track, otherwise the next one in the list.
    /// After "Clear Up Next" with nothing queued since, there is no next
    /// track: playback stops right away and the player is cleared.
    func playNext() {
        if let entry = playNextQueue.first {
            playNextQueue.removeFirst()
            startQueued(entry)
            return
        }
        if stopsAfterCurrent {
            stopPlayback()
            return
        }
        guard let next = adjacentTrack(offset: 1, wrap: repeatMode != .off) else { return }
        play(next)
    }

    /// Previous button: back in the list. From a queued track, back to the
    /// list track that was playing before the queue started.
    func playPrevious() {
        if currentIsQueued, let anchor = listAnchor {
            play(anchor)
            return
        }
        guard let previous = adjacentTrack(offset: -1, wrap: repeatMode != .off) else { return }
        play(previous)
    }

    /// Stop completely and clear the player: no track, no artwork, nothing
    /// in Up Next. Playing a track from the list starts afresh.
    private func stopPlayback() {
        guard currentItem != nil else { return }
        log("[PlayerModel] Stopped: Up Next was cleared")
        player.pause()
        player.removeAllItems()
        artworkTask?.cancel()
        preloaded = nil
        currentItem = nil
        currentTrack = nil
        albumArtwork = nil
        listAnchor = nil
        currentIsQueued = false
        stopsAfterCurrent = false
        clock.reset()
        statusMessage = "Stopped"
        updateNowPlaying()
        updateUpNext()
    }

    // MARK: - Play Next queue

    /// "Play Next": put tracks at the front of the queue, in the given order.
    /// If nothing is playing, the first one starts right away.
    func enqueueNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let entries = tracks.map { QueueEntry(id: UUID(), track: $0) }
        if currentItem == nil {
            playNextQueue.insert(contentsOf: entries.dropFirst(), at: 0)
            startQueued(entries[0])
        } else {
            playNextQueue.insert(contentsOf: entries, at: 0)
            statusMessage = tracks.count == 1
                ? "Playing next: \(tracks[0].name)"
                : "Playing next: \(tracks.count) tracks"
        }
    }

    /// Drag & drop in Up Next: move an entry to another entry's position
    /// (dragging down lands after it, dragging up lands before it).
    func moveQueued(_ id: UUID, to targetID: UUID) {
        guard id != targetID,
              let from = playNextQueue.firstIndex(where: { $0.id == id }),
              let to = playNextQueue.firstIndex(where: { $0.id == targetID }) else { return }
        var queue = playNextQueue
        let entry = queue.remove(at: from)
        queue.insert(entry, at: to)
        playNextQueue = queue
    }

    func moveQueuedToTop(_ id: UUID) {
        guard let index = playNextQueue.firstIndex(where: { $0.id == id }), index > 0 else { return }
        var queue = playNextQueue
        queue.insert(queue.remove(at: index), at: 0)
        playNextQueue = queue
    }

    func removeQueued(_ id: UUID) {
        playNextQueue.removeAll { $0.id == id }
    }

    func clearQueue() {
        playNextQueue = []
    }

    /// "Clear Up Next": empty the queue and stop after the current track.
    func clearUpNext() {
        stopsAfterCurrent = true
        if playNextQueue.isEmpty {
            preloadNext() // drop the pre-loaded list track
        } else {
            playNextQueue = [] // didSet pre-loads (nothing) again
        }
    }

    /// Jump to a queued track: it plays now, and the entries queued before it
    /// are dropped (like Apple Music).
    func playQueued(_ id: UUID) {
        guard let index = playNextQueue.firstIndex(where: { $0.id == id }) else { return }
        let entry = playNextQueue[index]
        playNextQueue.removeFirst(index + 1)
        startQueued(entry)
    }

    private func startQueued(_ entry: QueueEntry) {
        currentIsQueued = true
        start(entry.track)
    }

    // MARK: - Player observation

    private func setUpPlayerObservers() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            // Delivered on the main queue, so we are already on the main actor.
            MainActor.assumeIsolated {
                self?.handleTick(time.seconds)
            }
        }

        // One observer for all items; filtered to the current one in itemDidFinish
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                self?.itemDidFinish(item)
            }
        }

        // isPlaying mirrors the player's real state (it can pause on its own:
        // end of queue, audio device removed, stalls, …).
        statusObservation = Self.observeStatus(of: player) { [weak self] in
            self?.updateIsPlaying()
        }
    }

    /// KVO fires on whatever thread AVFoundation changes the status on.
    /// The handler is built here, outside the main actor, so it isn't
    /// main-actor-isolated (which would trap when called off the main
    /// thread); it hops to the main queue explicitly.
    private nonisolated static func observeStatus(
        of player: AVQueuePlayer,
        onChange: @escaping @MainActor @Sendable () -> Void
    ) -> NSKeyValueObservation {
        player.observe(\.timeControlStatus, options: [.initial, .new]) { _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { onChange() }
            }
        }
    }

    private func updateIsPlaying() {
        isPlaying = player.timeControlStatus != .paused
            && player.reasonForWaitingToPlay != .noItemToPlay
    }

    private func handleTick(_ time: TimeInterval) {
        guard currentItem != nil else { return }
        clock.currentTime = time
        let duration = player.currentItem?.duration.seconds ?? 0
        let finite = duration.isFinite ? duration : 0
        if clock.duration != finite { clock.duration = finite }
    }

    /// A track played to its natural end: count the play, then move on.
    private func itemDidFinish(_ item: AVPlayerItem?) {
        guard let item, item === currentItem, let finished = currentTrack else { return }
        log("[PlayerModel] Finished: \(finished.name) — \(finished.artist)")
        incrementPlayCount(for: finished)

        if let next = preloaded {
            // AVQueuePlayer already moved on to the queued item (gapless)
            preloaded = nil
            switch next.source {
            case .queue(let id):
                currentIsQueued = true
                playNextQueue.removeAll { $0.id == id }
            case .list:
                currentIsQueued = false
                listAnchor = next.track
            case .repeatCurrent:
                break
            }
            log("[PlayerModel] Auto-advancing to: \(next.track.name) — \(next.track.artist)")
            becomeCurrent(next.track, item: next.item)
        } else {
            // End of the queue: stop, keeping the track so Play restarts it
            currentItem = nil
            clock.currentTime = 0
            updateNowPlaying()
            updateUpNext()
        }
    }

    // MARK: - Queue, shuffle, repeat

    /// The queue for next/previous and continuous playback: the tracks currently
    /// displayed in the list, falling back to the full library if none was pushed.
    private var queue: [Track] {
        playbackQueue.isEmpty ? library : playbackQueue
    }

    /// The order tracks are played in: display order, or the shuffled order.
    private var playOrder: [Track] {
        isShuffling ? shuffledQueue : queue
    }

    /// The list track playback is positioned at: the current track, or while
    /// queued tracks play, the list track that played before them.
    private var listPosition: Track? {
        listAnchor ?? currentTrack
    }

    /// The track `offset` positions away from the list position in play order.
    private func adjacentTrack(offset: Int, wrap: Bool) -> Track? {
        let order = playOrder
        guard let current = listPosition, !order.isEmpty,
              let index = order.firstIndex(where: { $0.persistentID == current.persistentID }) else {
            return nil
        }
        var target = index + offset
        if wrap {
            target = ((target % order.count) + order.count) % order.count
        } else if !order.indices.contains(target) {
            return nil
        }
        return order[target]
    }

    /// The track that should follow the current one when it ends:
    /// repeat-one → the same track; else the first queued track; else the list.
    private var trackAfterCurrent: (track: Track, source: NextSource)? {
        if stopsAfterCurrent {
            // Only tracks queued after clearing; then stop (repeat is ignored)
            return playNextQueue.first.map { ($0.track, .queue($0.id)) }
        }
        if repeatMode == .one, let current = currentTrack {
            return (current, .repeatCurrent)
        }
        if let entry = playNextQueue.first {
            return (entry.track, .queue(entry.id))
        }
        return adjacentTrack(offset: 1, wrap: repeatMode == .all).map { ($0, .list) }
    }

    /// Queue the upcoming track behind the current one, for gapless playback.
    /// Called whenever the current track, queue, shuffle or repeat changes.
    private func preloadNext() {
        defer { updateUpNext() }
        // If the player already advanced to the queued item and the end-of-track
        // notification hasn't been handled yet, leave the queue alone:
        // itemDidFinish will catch up and preload from there.
        guard player.currentItem === currentItem else { return }

        let next = currentItem == nil ? nil : trackAfterCurrent
        if preloaded?.track.persistentID == next?.track.persistentID, preloaded?.source == next?.source {
            return // already queued (or nothing to queue)
        }
        if let old = preloaded {
            player.remove(old.item)
            preloaded = nil
        }
        // Problems with the upcoming file aren't reported until it would play
        guard let next, let current = currentItem,
              case .success(let url) = resolveFileURL(for: next.track) else { return }
        let item = makeItem(url: url)
        guard player.canInsert(item, after: current) else { return }
        player.insert(item, after: current)
        preloaded = (next.track, item, next.source)
    }

    /// Recompute `upNext`: the repeating track (repeat-one), every queued
    /// track, then where the list continues — up to `upNextCount` rows.
    private func updateUpNext() {
        var items: [UpNextItem] = []
        let active = currentItem != nil && !stopsAfterCurrent
        if active, repeatMode == .one, let current = currentTrack {
            items.append(.upcoming(current, position: 0))
        }
        items += playNextQueue.map(UpNextItem.queued)

        if active, repeatMode != .one, items.count < Self.upNextCount, let anchor = listPosition {
            let order = playOrder
            if let index = order.firstIndex(where: { $0.persistentID == anchor.persistentID }) {
                for step in 1...(Self.upNextCount - items.count) {
                    var target = index + step
                    if repeatMode == .all {
                        target %= order.count
                        if target == index { break } // wrapped round to the start
                    } else if target >= order.count {
                        break
                    }
                    items.append(.upcoming(order[target], position: step))
                }
            }
        }
        if items != upNext {
            upNext = items
        }
    }

    private func queueDidChange(from old: [Track]) {
        if isShuffling {
            // Reshuffle only if the set of tracks changed, not when e.g. a
            // rating update re-sent the same tracks.
            if old.count != playbackQueue.count
                || Set(old.lazy.map(\.persistentID)) != Set(playbackQueue.lazy.map(\.persistentID)) {
                rebuildShuffleOrder()
            }
        }
        preloadNext()
    }

    private func rebuildShuffleOrder() {
        guard isShuffling else {
            shuffledQueue = []
            return
        }
        var order = queue.shuffled()
        // Start the shuffled order at the current track, so "next" walks
        // through every other track before coming back to it.
        if let id = listPosition?.persistentID,
           let i = order.firstIndex(where: { $0.persistentID == id }) {
            order.swapAt(0, i)
        }
        shuffledQueue = order
    }

    // MARK: - Artwork

    /// Load embedded artwork from the audio file's metadata.
    /// Many files have no embedded art — albumArtwork stays nil in that case.
    private func loadArtwork(for item: AVPlayerItem, trackID: UInt64) {
        albumArtwork = nil
        artworkTask?.cancel()
        let asset = item.asset
        artworkTask = Task {
            guard let metadata = try? await asset.load(.commonMetadata) else { return }
            for entry in metadata where entry.commonKey == .commonKeyArtwork {
                guard let data = try? await entry.load(.dataValue),
                      let image = NSImage(data: data) else { continue }
                // Only apply if this track is still the current one
                guard !Task.isCancelled, currentTrack?.persistentID == trackID else { return }
                albumArtwork = image
                updateNowPlaying()
                return
            }
        }
    }

    // MARK: - Now Playing & media keys

    private func updateNowPlaying() {
        let center = MPNowPlayingInfoCenter.default()
        guard let track = currentTrack else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: Double(track.durationMs) / 1000,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: clock.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let artwork = albumArtwork {
            info[MPMediaItemPropertyArtwork] = Self.nowPlayingArtwork(artwork)
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : (currentItem == nil ? .stopped : .paused)
    }

    /// The system may ask for the artwork image on any thread, so the
    /// provider closure is built outside the main actor.
    private nonisolated static func nowPlayingArtwork(_ image: NSImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    /// Media keys, AirPods/headphone controls and Control Center.
    private func setUpRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        let target = WeakPlayer(self)

        Self.handle(commands.playCommand, target) { $0.resume() }
        Self.handle(commands.pauseCommand, target) { $0.player.pause() }
        Self.handle(commands.togglePlayPauseCommand, target) { $0.togglePlayPause() }
        Self.handle(commands.nextTrackCommand, target) { $0.playNext() }
        Self.handle(commands.previousTrackCommand, target) { $0.playPrevious() }
        Self.handlePositionChanges(commands.changePlaybackPositionCommand, target)
    }

    /// Weak, Sendable reference to the player for remote-command handlers.
    private struct WeakPlayer: Sendable {
        weak var model: PlayerModel?
        init(_ model: PlayerModel) { self.model = model }
    }

    // Remote command handlers may be called on any thread: they are built
    // outside the main actor and hop to it explicitly.

    private nonisolated static func handle(
        _ command: MPRemoteCommand,
        _ target: WeakPlayer,
        _ action: @escaping @MainActor @Sendable (PlayerModel) -> Void
    ) {
        command.isEnabled = true
        command.addTarget { _ in
            Task { @MainActor in
                if let model = target.model { action(model) }
            }
            return .success
        }
    }

    private nonisolated static func handlePositionChanges(_ command: MPChangePlaybackPositionCommand, _ target: WeakPlayer) {
        command.isEnabled = true
        command.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in target.model?.seek(to: position) }
            return .success
        }
    }

    // MARK: - Local library updates

    /// Modify a track in the local library (and currentTrack) in place.
    private func updateTrack(_ id: UInt64, _ change: (inout Track) -> Void) {
        guard let index = libraryIndex[id], library.indices.contains(index) else { return }
        change(&library[index])
        let updated = library[index]
        if currentTrack?.persistentID == id {
            currentTrack = updated
        }
        libraryChanges.send(.updated(updated))
    }

    /// Quote a Swift string as an AppleScript string literal.
    private func appleScriptLiteral(_ string: String) -> String {
        let escaped = string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// AppleScript that finds the track by its persistent ID (the same ID as in
    /// Library.musicdb) and runs `body` on it as `t`. Matching by ID rather than
    /// name + artist means duplicates (live versions, compilations, …) are never
    /// confused.
    private func musicScript(for track: Track, body: String) -> String {
        """
        tell application "Music"
            set matches to (every file track of library playlist 1 whose persistent ID is \(appleScriptLiteral(track.persistentIDHex)))
            if (count of matches) is 0 then return "NOT_FOUND"
            set t to item 1 of matches
        \(body)
        end tell
        """
    }

    // MARK: - Rating sync via AppleScript

    /// Set the star rating in Apple Music via AppleScript.
    /// Rating is 0-100 in steps of 20 (0=unrated, 20=1-star, ..., 100=5-star).
    ///
    /// The local library is updated immediately so the stars respond without
    /// delay. The AppleScript runs in the background; if Music.app rejects the
    /// change, the local rating is rolled back.
    func setRating(for track: Track, rating: UInt8) {
        log("[PlayerModel] setRating: \(track.name), rating=\(rating)")

        let id = track.persistentID
        ratingRequestCounter += 1
        let request = ratingRequestCounter
        let confirmed = pendingRatings[id]?.confirmed
            ?? libraryIndex[id].map { library[$0].rating }
            ?? track.rating
        pendingRatings[id] = PendingRating(request: request, rating: rating, confirmed: confirmed)
        updateTrack(id) { $0.rating = rating }

        let script = musicScript(for: track, body: """
            set rating of t to \(rating)
            return (rating of t) as string
        """)

        MusicScriptRunner.run(script) { [weak self] result in
            guard let self else { return }
            let isLatest = pendingRatings[id]?.request == request

            switch result {
            case .success(let value) where value != "NOT_FOUND":
                let synced = UInt8(value) ?? rating
                log("[PlayerModel] Rating synced: \(track.name) → \(synced)")
                let stars = synced / 20
                statusMessage = "Rating synced: \(track.name) → \(stars) star\(stars == 1 ? "" : "s")"
                if isLatest {
                    // Music.app may store a different value than requested; adopt it
                    pendingRatings[id] = nil
                    updateTrack(id) { $0.rating = synced }
                } else {
                    // A newer request is in flight; this is now the confirmed value
                    pendingRatings[id]?.confirmed = synced
                }
            case .success:
                log("[PlayerModel] Track NOT_FOUND for rating: \(track.name) [\(track.persistentIDHex)]")
                statusMessage = "Track not found in Music.app: \(track.name)"
                if isLatest { rollbackRating(id) }
            case .failure(let error):
                log("[PlayerModel] setRating error: \(error)")
                statusMessage = "Rating sync failed: \(error)"
                if isLatest { rollbackRating(id) }
            }
        }
    }

    private func rollbackRating(_ id: UInt64) {
        guard let pending = pendingRatings.removeValue(forKey: id) else { return }
        updateTrack(id) { $0.rating = pending.confirmed }
    }

    // MARK: - Play count sync via AppleScript

    /// Increment the play count in Apple Music via AppleScript.
    /// This is the safe write path — Apple handles encryption, checksums, and iCloud sync.
    /// Runs in the background, so the next track starts without waiting for Music.app.
    func incrementPlayCount(for track: Track) {
        log("[PlayerModel] incrementPlayCount: \(track.name) — \(track.artist) [\(track.persistentIDHex)]")

        let script = musicScript(for: track, body: """
            set played count of t to (played count of t) + 1
            set played date of t to current date
            return (played count of t) as string
        """)

        let id = track.persistentID
        let playedAt = Date()
        MusicScriptRunner.run(script) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let newCount) where newCount != "NOT_FOUND":
                log("[PlayerModel] Play count synced: \(track.name) → \(newCount)")
                statusMessage = "Play count synced: \(track.name) → \(newCount) plays"
                updateTrack(id) { current in
                    current.playCount = UInt32(newCount) ?? current.playCount + 1
                    current.lastPlayedDate = playedAt
                    current.hasBeenPlayed = true
                }
            case .success:
                log("[PlayerModel] Track NOT_FOUND in Music.app: \(track.name) [\(track.persistentIDHex)]")
                statusMessage = "Track not found in Music.app: \(track.name)"
            case .failure(let error):
                log("[PlayerModel] Play count AppleScript error: \(error)")
                statusMessage = "Play count sync failed: \(error)"
            }
        }
    }
}

// MARK: - AppleScript runner

/// Runs AppleScript on a private serial queue, so Apple events to Music.app
/// never block the main thread (UI, or starting the next track).
///
/// Scripts run one at a time in submission order, and completions are
/// delivered on the main actor in that same order — so two quick rating
/// clicks are applied in the order they were made.
enum MusicScriptRunner {
    struct ScriptError: Error, CustomStringConvertible, Sendable {
        let description: String
    }

    private static let queue = DispatchQueue(
        label: "com.soundsphere.SoundPlayer.applescript",
        qos: .userInitiated
    )

    static func run(
        _ source: String,
        completion: @escaping @MainActor @Sendable (Result<String, ScriptError>) -> Void
    ) {
        queue.async {
            let result = execute(source)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(result) }
            }
        }
    }

    private static func execute(_ source: String) -> Result<String, ScriptError> {
        guard let script = NSAppleScript(source: source) else {
            return .failure(ScriptError(description: "Failed to create AppleScript"))
        }
        var errorInfo: NSDictionary?
        let output = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let message = errorInfo[NSAppleScript.errorMessage] as? String ?? "\(errorInfo)"
            let number = errorInfo[NSAppleScript.errorNumber] as? Int
            return .failure(ScriptError(description: number.map { "\(message) (\($0))" } ?? message))
        }
        return .success(output.stringValue ?? "")
    }
}

// MARK: - Library file watcher

/// Calls `onChange` when the library file is modified or replaced, debounced so
/// a save in progress triggers a single reload once it has settled.
///
/// Watches both the file (in-place writes) and its folder (atomic saves that
/// replace the file), and compares modification date + size before firing.
@MainActor
final class LibraryWatcher {
    private let path: String
    private let onChange: () -> Void
    private var fileSource: DispatchSourceFileSystemObject?
    private var folderSource: DispatchSourceFileSystemObject?
    private var pendingCheck: DispatchWorkItem?
    private var lastSignature: Signature?

    private struct Signature: Equatable {
        let modified: Date?
        let size: Int?
    }

    init(path: String, onChange: @escaping () -> Void) {
        self.path = path
        self.onChange = onChange
        lastSignature = signature()
        folderSource = makeSource(for: (path as NSString).deletingLastPathComponent, events: .write)
        watchFile()
    }

    func stop() {
        pendingCheck?.cancel()
        fileSource?.cancel()
        folderSource?.cancel()
        fileSource = nil
        folderSource = nil
    }

    private func watchFile() {
        fileSource?.cancel()
        fileSource = makeSource(for: path, events: [.write, .extend, .delete, .rename])
    }

    private func makeSource(for path: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleCheck() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func scheduleCheck() {
        pendingCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.check() }
        }
        pendingCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func check() {
        watchFile() // re-arm: an atomic save replaced the file we had open
        let current = signature()
        guard current != lastSignature, current.size != nil else { return }
        lastSignature = current
        onChange()
    }

    private func signature() -> Signature {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return Signature(
            modified: attributes?[.modificationDate] as? Date,
            size: (attributes?[.size] as? NSNumber)?.intValue
        )
    }
}

// MARK: - Logging

/// Logs to stdout and to ~/Library/Logs/SoundPlayer.log, so errors stay
/// visible even when the app is launched normally (no stdout attached).
/// File writes happen on a background queue with one long-lived handle.
final class AppLog: @unchecked Sendable {
    static let shared = AppLog()

    private let queue = DispatchQueue(label: "com.soundsphere.SoundPlayer.log", qos: .utility)
    /// Only accessed on `queue`.
    private var handle: FileHandle?

    func write(_ message: String) {
        print(message)
        let line = "\(Date()) \(message)\n"
        queue.async { [self] in
            if handle == nil {
                let path = NSHomeDirectory() + "/Library/Logs/SoundPlayer.log"
                if !FileManager.default.fileExists(atPath: path) {
                    FileManager.default.createFile(atPath: path, contents: nil)
                }
                handle = FileHandle(forWritingAtPath: path)
                _ = try? handle?.seekToEnd()
            }
            // Logging must never interfere with playback
            try? handle?.write(contentsOf: Data(line.utf8))
        }
    }
}

// MARK: - Sorting helpers

extension Track {
    /// The track's file location (whether or not the file exists).
    var fileURL: URL? {
        guard let path = filePath else { return nil }
        if path.hasPrefix("file:"), let url = URL(string: path), url.isFileURL {
            return url // handles file:///…, file://localhost/… and percent-encoding
        }
        return URL(fileURLWithPath: path)
    }

    /// Non-optional last-played date, for sorting (never played sorts first).
    var lastPlayedSortDate: Date { lastPlayedDate ?? .distantPast }
}

import Foundation
import Combine
import MusicDbParser

/// Sidebar source selection.
enum SourceItem: Hashable {
    case library
    case genre(String)
    case artist(String)
    case album(String)
    /// A playlist or folder from Music.app, by persistent ID.
    case playlist(UInt64)
}

/// One line of the sidebar's Playlists section (folders are expanded
/// and collapsed by the view; `ancestors` tells which folders hide a row).
struct PlaylistRow: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case folder, smart, regular, favourites }

    let id: UInt64
    let name: String
    let kind: Kind
    /// Enclosing folders, outermost first.
    let ancestors: [UInt64]
    /// Tracks of this playlist that are in the library.
    let count: Int

    var depth: Int { ancestors.count }

    var icon: String {
        switch kind {
        case .folder: return "folder"
        case .smart: return "gearshape"
        case .regular: return "music.note.list"
        case .favourites: return "star"
        }
    }
}

/// Totals for the status bar: the tracks currently shown in the list.
struct LibrarySummary: Equatable, Sendable {
    var trackCount = 0
    /// Combined length of all tracks.
    var totalSeconds: Double = 0

    mutating func add(_ track: Track) {
        trackCount += 1
        totalSeconds += Double(track.durationMs) / 1000
    }
}

/// Holds the browsing state (sidebar source, search, Genre/Artist/Album
/// browser, sort) and caches every list derived from the library.
///
/// Lists are recomputed only when one of their inputs changes, never as a
/// side effect of a view re-rendering. Sorting and searching use precomputed
/// case- and accent-insensitive keys, so they stay fast with 30k+ tracks.
@MainActor
final class LibraryBrowserModel: ObservableObject {

    // MARK: - Inputs

    @Published var selectedSource: SourceItem? = .library {
        didSet {
            guard selectedSource != oldValue else { return }
            applyPlaylistSort(from: oldValue)
            refilter()
        }
    }
    @Published var searchText = "" { didSet { if searchText != oldValue { refilter() } } }
    @Published var browserGenre: String? { didSet { if browserGenre != oldValue { refilter() } } }
    @Published var browserArtist: String? { didSet { if browserArtist != oldValue { refilter() } } }
    @Published var browserAlbum: String? { didSet { if browserAlbum != oldValue { refilter() } } }
    /// Driven by the track table's column headers.
    @Published var sortOrder = [KeyPathComparator(\Track.artist)] {
        didSet { if sortOrder != oldValue, !isSwitchingSort { resort() } }
    }

    // MARK: - Derived (read-only for views)

    /// Sidebar lists: depend on the library only.
    @Published private(set) var genres: [String] = []
    @Published private(set) var artists: [String] = []
    @Published private(set) var albums: [String] = []

    /// Column browser lists: cascade Genre → Artist → Album.
    @Published private(set) var browserGenres: [String] = []
    @Published private(set) var browserArtists: [String] = []
    @Published private(set) var browserAlbums: [String] = []

    /// Tracks shown in the track list, filtered and sorted.
    @Published private(set) var sortedTracks: [Track] = []

    /// Totals of the tracks currently shown (source, search and browser
    /// filters applied); nil until the library has loaded.
    @Published private(set) var summary: LibrarySummary?

    /// Music.app's playlists and folders, in its sidebar order.
    @Published private(set) var playlistRows: [PlaylistRow] = []

    // MARK: - Private

    /// Folded (lowercased, accent-free) strings used for sorting and search.
    private struct Keys: Sendable {
        let name, artist, album, genre: String
        /// name + artist + album, for search
        let search: String
        /// The original strings, to tell whether a cached entry is still valid.
        let source: [String]

        init(_ track: Track, fold: (String) -> String) {
            name = fold(track.name)
            artist = fold(track.artist)
            album = fold(track.album)
            genre = fold(track.genre)
            search = name + "\u{1}" + artist + "\u{1}" + album
            source = [track.name, track.artist, track.album, track.genre]
        }

        func matches(_ track: Track) -> Bool {
            source == [track.name, track.artist, track.album, track.genre]
        }
    }

    private struct Entry: Sendable {
        var track: Track
        let keys: Keys
    }

    /// Plain numbers to sort by: text columns are pre-ranked (position in
    /// folded alphabetical order), so sorting never compares strings and
    /// copying a value costs nothing — fast even in Debug builds.
    private struct SortFields: Sendable {
        var name: Int32 = 0, artist: Int32 = 0, album: Int32 = 0, genre: Int32 = 0
        var duration: UInt32, plays: UInt32, lastPlayed: Double, rating: UInt8
        let disc: UInt16, trackNumber: UInt16

        init(_ track: Track) {
            disc = track.discNumber
            trackNumber = track.trackNumber
            duration = track.durationMs
            plays = track.playCount
            lastPlayed = track.lastPlayedSortDate.timeIntervalSinceReferenceDate
            rating = track.rating
        }

        mutating func updatePlayData(from track: Track) {
            plays = track.playCount
            lastPlayed = track.lastPlayedSortDate.timeIntervalSinceReferenceDate
            rating = track.rating
        }
    }

    /// Everything derived from a full library load, built off the main thread.
    private struct LibraryIndex: Sendable {
        var entries: [Entry] = []
        var fields: [SortFields] = []
        var entryIndex: [UInt64: Int] = [:]
        var keyCache: [UInt64: Keys] = [:]
        var genres: [String] = []
        var artists: [String] = []
        var albums: [String] = []
        /// Playlist ID → indices into `entries`, in playlist order, each
        /// track once (a Table can't show the same track twice).
        var playlistEntries: [UInt64: [Int]] = [:]
        var playlistRows: [PlaylistRow] = []
    }

    private enum SortKey {
        case name, artist, album, genre, time, plays, lastPlayed, rating

        init(_ keyPath: PartialKeyPath<Track>) {
            switch keyPath {
            case \Track.name: self = .name
            case \Track.album: self = .album
            case \Track.genre: self = .genre
            case \Track.durationMs: self = .time
            case \Track.playCount: self = .plays
            case \Track.lastPlayedSortDate: self = .lastPlayed
            case \Track.rating: self = .rating
            default: self = .artist
            }
        }

        /// Whether a play count / rating update can move a track in this order.
        var dependsOnPlayData: Bool {
            self == .plays || self == .lastPlayed || self == .rating
        }
    }

    private let playerModel: PlayerModel
    private var entries: [Entry] = []
    /// Parallel to `entries`.
    private var fields: [SortFields] = []
    /// persistentID → index in `entries`.
    private var entryIndex: [UInt64: Int] = [:]
    /// Playlist ID → indices into `entries`, in playlist order.
    private var playlistEntries: [UInt64: [Int]] = [:]
    /// Entry index → position in the open playlist; used while no column
    /// sort is chosen, so playlists play in the order set up in Music.
    private var playlistPosition: [Int: Int] = [:]
    /// Keys survive reloads: only new or renamed tracks are folded again.
    private var keyCache: [UInt64: Keys] = [:]
    /// Increments per reload, so an outdated background build is discarded.
    private var reloadGeneration = 0
    /// Track updates that arrived while a reload was being indexed.
    private var updatesDuringReload: [UInt64: Track] = [:]
    /// Folded form of browser/sidebar strings, for sorting those lists.
    private var foldCache: [String: String] = [:]
    /// Indices into `entries` matching the current filters, unsorted.
    private var filtered: [Int] = []
    /// persistentID → position in `sortedTracks`.
    private var sortedPosition: [UInt64: Int] = [:]
    /// Guards against re-entrancy when refilter() clears stale browser selections.
    private var isRefiltering = false
    /// The sort in use before a playlist was opened; restored when leaving it.
    private var sortBeforePlaylist: [KeyPathComparator<Track>]?
    /// Set while a source switch changes the sort (refilter() sorts anyway).
    private var isSwitchingSort = false
    private var cancellables = Set<AnyCancellable>()

    init(playerModel: PlayerModel) {
        self.playerModel = playerModel
        playerModel.libraryChanges
            .sink { [weak self] change in
                switch change {
                case .reloaded(let tracks, let playlists): self?.libraryReloaded(tracks, playlists: playlists)
                case .updated(let track): self?.trackUpdated(track)
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Library changes

    private func libraryReloaded(_ tracks: [Track], playlists: [Playlist]) {
        reloadGeneration += 1
        let generation = reloadGeneration
        updatesDuringReload = [:]
        let cache = keyCache

        // Folding, ranking and the sidebar lists take a while for 30k tracks:
        // build them off the main thread, then swap them in.
        Task {
            let index = await Task.detached(priority: .userInitiated) {
                Self.buildIndex(tracks, playlists: playlists, cache: cache)
            }.value
            guard generation == reloadGeneration else { return }
            apply(index)
        }
    }

    private func apply(_ index: LibraryIndex) {
        entries = index.entries
        fields = index.fields
        entryIndex = index.entryIndex
        keyCache = index.keyCache
        // Play data that changed while the index was being built
        for (id, track) in updatesDuringReload {
            if let i = entryIndex[id] {
                entries[i].track = track
                fields[i].updatePlayData(from: track)
            }
        }
        updatesDuringReload = [:]
        playlistEntries = index.playlistEntries
        if playlistRows != index.playlistRows { playlistRows = index.playlistRows }
        // The open playlist was deleted in Music.app
        if case .playlist(let id) = selectedSource, playlistEntries[id] == nil {
            selectedSource = .library
        }

        if genres != index.genres { genres = index.genres }
        if artists != index.artists { artists = index.artists }
        if albums != index.albums { albums = index.albums }
        refilter()
    }

    private nonisolated static func buildIndex(
        _ tracks: [Track],
        playlists: [Playlist],
        cache: [UInt64: Keys]
    ) -> LibraryIndex {
        var index = LibraryIndex()
        index.keyCache.reserveCapacity(tracks.count)
        index.entryIndex.reserveCapacity(tracks.count)
        index.entries.reserveCapacity(tracks.count)
        index.fields.reserveCapacity(tracks.count)

        for (i, track) in tracks.enumerated() {
            let keys: Keys
            if let cached = cache[track.persistentID], cached.matches(track) {
                keys = cached
            } else {
                keys = Keys(track, fold: fold)
            }
            index.keyCache[track.persistentID] = keys
            index.entryIndex[track.persistentID] = i
            index.entries.append(Entry(track: track, keys: keys))
            index.fields.append(SortFields(track))
        }

        // Rank each text column: equal folded strings share a rank
        func ranks(_ values: [String]) -> [Int32] {
            let order = values.indices.sorted { values[$0] < values[$1] }
            var result = [Int32](repeating: 0, count: values.count)
            var rank: Int32 = 0
            for (position, i) in order.enumerated() {
                if position > 0, values[i] != values[order[position - 1]] { rank += 1 }
                result[i] = rank
            }
            return result
        }
        let nameRanks = ranks(index.entries.map(\.keys.name))
        let artistRanks = ranks(index.entries.map(\.keys.artist))
        let albumRanks = ranks(index.entries.map(\.keys.album))
        let genreRanks = ranks(index.entries.map(\.keys.genre))
        for i in index.fields.indices {
            index.fields[i].name = nameRanks[i]
            index.fields[i].artist = artistRanks[i]
            index.fields[i].album = albumRanks[i]
            index.fields[i].genre = genreRanks[i]
        }

        index.genres = sortedDistinct(index.entries.lazy.map(\.track.genre), fold: fold)
        index.artists = sortedDistinct(index.entries.lazy.map(\.track.artist), fold: fold)
        // By name only: most compilations here have no album artist set, so
        // splitting by artist would break them into one entry per track artist.
        index.albums = sortedDistinct(index.entries.lazy.map(\.track.album), fold: fold)
        buildPlaylists(playlists, into: &index)
        return index
    }

    /// Resolve playlist items to library entries and lay out the sidebar
    /// rows: top level first, each folder followed by its contents.
    private nonisolated static func buildPlaylists(_ playlists: [Playlist], into index: inout LibraryIndex) {
        let visible = playlists.filter(\.isUserVisible)
        let visibleIDs = Set(visible.map(\.persistentID))
        var children: [UInt64?: [Playlist]] = [:]
        for playlist in visible {
            // A parent that isn't shown (shouldn't happen) puts it at the top
            let parent = playlist.parentID.flatMap { visibleIDs.contains($0) ? $0 : nil }
            children[parent, default: []].append(playlist)
        }

        func add(_ playlist: Playlist, ancestors: [UInt64]) {
            var seen = Set<Int>()
            let items = playlist.trackIDs.compactMap { id -> Int? in
                guard let i = index.entryIndex[id], seen.insert(i).inserted else { return nil }
                return i
            }
            index.playlistEntries[playlist.persistentID] = items
            let kind: PlaylistRow.Kind = playlist.isFolder ? .folder
                : playlist.distinguishedKind == 61 ? .favourites
                : playlist.isSmart ? .smart : .regular
            index.playlistRows.append(PlaylistRow(
                id: playlist.persistentID,
                name: playlist.name,
                kind: kind,
                ancestors: ancestors,
                count: items.count
            ))
            // Guard against a folder loop in a damaged file
            guard ancestors.count < 16, !ancestors.contains(playlist.persistentID) else { return }
            for child in children[playlist.persistentID] ?? [] {
                add(child, ancestors: ancestors + [playlist.persistentID])
            }
        }
        for playlist in children[nil] ?? [] {
            add(playlist, ancestors: [])
        }
    }

    /// A single track's play data changed: patch it in place instead of
    /// rebuilding everything. Re-sort only if the sort column is affected.
    private func trackUpdated(_ track: Track) {
        let id = track.persistentID
        updatesDuringReload[id] = track // re-applied if a reload is being indexed
        guard let i = entryIndex[id] else { return }
        entries[i].track = track
        fields[i].updatePlayData(from: track)
        // Smart playlist contents follow when Music.app saves the library
        // (the file watcher reloads it).

        guard let position = sortedPosition[id] else { return }
        if SortKey(sortOrder.first?.keyPath ?? \Track.artist).dependsOnPlayData {
            resort()
        } else {
            sortedTracks[position] = track
            // The player's queue may keep the old copy: it only uses the
            // order and IDs, and looks up the current data when playing.
        }
    }

    /// Back to "All Genres / All Artists / All Albums", in one update.
    func clearBrowserSelection() {
        guard browserGenre != nil || browserArtist != nil || browserAlbum != nil else { return }
        isRefiltering = true // suppress the three individual refilters
        browserGenre = nil
        browserArtist = nil
        browserAlbum = nil
        isRefiltering = false
        refilter()
    }

    /// Opening a playlist shows it in its own order (no column sorted;
    /// clicking a column header still sorts it); leaving playlists restores
    /// the sort that was in use before.
    private func applyPlaylistSort(from previous: SourceItem?) {
        let wasPlaylist: Bool
        if case .playlist = previous { wasPlaylist = true } else { wasPlaylist = false }

        isSwitchingSort = true
        defer { isSwitchingSort = false }

        if case .playlist = selectedSource {
            if !wasPlaylist { sortBeforePlaylist = sortOrder }
            sortOrder = []
        } else if wasPlaylist, let saved = sortBeforePlaylist {
            sortOrder = saved
            sortBeforePlaylist = nil
        }
    }

    // MARK: - Recomputation

    /// Recompute the browser lists and the filtered track list.
    private func refilter() {
        guard !isRefiltering else { return }
        isRefiltering = true
        defer { isRefiltering = false }

        // Sidebar source
        var result = Array(entries.indices)
        playlistPosition = [:]
        switch selectedSource {
        case .library, nil:
            break
        case .playlist(let id):
            result = playlistEntries[id] ?? []
            playlistPosition.reserveCapacity(result.count)
            for (position, i) in result.enumerated() { playlistPosition[i] = position }
        case .genre(let g):
            result = result.filter { entries[$0].track.genre == g }
        case .artist(let a):
            result = result.filter { entries[$0].track.artist == a }
        case .album(let a):
            result = result.filter { entries[$0].track.album == a }
        }

        // Search (case- and accent-insensitive)
        let query = Self.fold(searchText.trimmingCharacters(in: .whitespaces))
        if !query.isEmpty {
            result = result.filter { entries[$0].keys.search.contains(query) }
        }

        // Cascade: each list is built from the tracks left by the columns to
        // its left. A selection that no longer exists is cleared on the way
        // (the didSet re-entry is suppressed by isRefiltering).
        let genreList = sortedDistinct(result.lazy.map { self.entries[$0].track.genre })
        if let g = browserGenre, !genreList.contains(g) { browserGenre = nil }
        if let g = browserGenre { result = result.filter { entries[$0].track.genre == g } }

        let artistList = sortedDistinct(result.lazy.map { self.entries[$0].track.artist })
        if let a = browserArtist, !artistList.contains(a) { browserArtist = nil }
        if let a = browserArtist { result = result.filter { entries[$0].track.artist == a } }

        let albumList = sortedDistinct(result.lazy.map { self.entries[$0].track.album })
        if let al = browserAlbum, !albumList.contains(al) { browserAlbum = nil }
        if let al = browserAlbum { result = result.filter { entries[$0].track.album == al } }

        // Only publish lists that actually changed, to avoid needless re-renders
        if browserGenres != genreList { browserGenres = genreList }
        if browserArtists != artistList { browserArtists = artistList }
        if browserAlbums != albumList { browserAlbums = albumList }

        filtered = result

        // Footer totals follow what's shown
        var shown = LibrarySummary()
        for i in result { shown.add(entries[i].track) }
        if summary != shown { summary = shown }

        resort()
    }

    /// Re-sort the filtered tracks and hand the result to the player as its queue.
    private func resort() {
        let comparator = sortOrder.first ?? KeyPathComparator(\Track.artist)
        let key = SortKey(comparator.keyPath)
        let ascending = comparator.order == .forward
        let fields = self.fields

        let order: [Int]
        if sortOrder.isEmpty, !playlistPosition.isEmpty {
            // A playlist with no column sorted: Music.app's playlist order
            let positions = playlistPosition
            order = filtered.sorted { positions[$0, default: .max] < positions[$1, default: .max] }
        } else {
            order = filtered.sorted { i, j in
                let a = fields[i], b = fields[j]
                // Primary column in the chosen direction…
                let primary = Self.compare(a, b, by: key)
                if primary != 0 { return ascending ? primary < 0 : primary > 0 }
                // …then always artist → album → disc → track number → title
                // ascending, so albums play in their running order
                if key != .artist, a.artist != b.artist { return a.artist < b.artist }
                if key != .album, a.album != b.album { return a.album < b.album }
                if a.disc != b.disc { return a.disc < b.disc }
                if a.trackNumber != b.trackNumber { return a.trackNumber < b.trackNumber }
                if key != .name, a.name != b.name { return a.name < b.name }
                return i < j // deterministic
            }
        }

        var positions: [UInt64: Int] = [:]
        positions.reserveCapacity(order.count)
        sortedTracks = order.enumerated().map { position, i in
            positions[entries[i].track.persistentID] = position
            return entries[i].track
        }
        sortedPosition = positions
        playerModel.playbackQueue = sortedTracks
    }

    /// -1, 0 or 1. Written out per column (no generics, no allocations):
    /// this runs ~500k times per sort of a large library.
    private static func compare(_ a: SortFields, _ b: SortFields, by key: SortKey) -> Int {
        switch key {
        case .name: return a.name == b.name ? 0 : (a.name < b.name ? -1 : 1)
        case .artist: return a.artist == b.artist ? 0 : (a.artist < b.artist ? -1 : 1)
        case .album: return a.album == b.album ? 0 : (a.album < b.album ? -1 : 1)
        case .genre: return a.genre == b.genre ? 0 : (a.genre < b.genre ? -1 : 1)
        case .time: return a.duration == b.duration ? 0 : (a.duration < b.duration ? -1 : 1)
        case .plays: return a.plays == b.plays ? 0 : (a.plays < b.plays ? -1 : 1)
        case .lastPlayed: return a.lastPlayed == b.lastPlayed ? 0 : (a.lastPlayed < b.lastPlayed ? -1 : 1)
        case .rating: return a.rating == b.rating ? 0 : (a.rating < b.rating ? -1 : 1)
        }
    }

    // MARK: - Helpers

    private nonisolated static func fold(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Distinct non-empty values, sorted case- and accent-insensitively
    /// (folded strings are cached across calls).
    private func sortedDistinct<S: Sequence>(_ values: S) -> [String] where S.Element == String {
        Self.sortedDistinct(values) { value in
            if let cached = foldCache[value] { return cached }
            let key = Self.fold(value)
            foldCache[value] = key
            return key
        }
    }

    private nonisolated static func sortedDistinct<S: Sequence>(
        _ values: S,
        fold: (String) -> String
    ) -> [String] where S.Element == String {
        let distinct = Set(values.filter { !$0.isEmpty })
        var keyed: [(key: String, value: String)] = []
        keyed.reserveCapacity(distinct.count)
        for value in distinct {
            keyed.append((fold(value), value))
        }
        keyed.sort { $0.key != $1.key ? $0.key < $1.key : $0.value < $1.value }
        return keyed.map(\.value)
    }
}

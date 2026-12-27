import Foundation

/// A track from the Apple Music library.
public struct Track: CustomStringConvertible, Sendable, Identifiable {
    public var id: UInt64 { persistentID }

    public let persistentID: UInt64
    public var name: String
    public var artist: String
    public var album: String
    public var genre: String
    public var filePath: String?
    public var playCount: UInt32
    public var skipCount: UInt32
    public var lastPlayedDate: Date?
    public var lastSkippedDate: Date?
    public var dateAdded: Date?
    public var durationMs: UInt32
    public var bitRate: UInt32
    public var hasBeenPlayed: Bool
    /// Star rating: 0-100 in steps of 20 (0=unrated, 20=1-star, ..., 100=5-star)
    public var rating: UInt8
    /// Love/favorite state: 0=neutral, 1=cleared, 2=loved, 3=disliked
    public var suggestionFlag: UInt16
    /// Track number within its disc (0 = not set)
    public var trackNumber: UInt16
    /// Disc number (0 = not set)
    public var discNumber: UInt16

    public var starCount: Int {
        Int(rating) / 20
    }

    public var isLoved: Bool {
        (suggestionFlag & 0xFF) == 2
    }

    public init(
        persistentID: UInt64,
        name: String,
        artist: String,
        album: String,
        genre: String,
        filePath: String?,
        playCount: UInt32,
        skipCount: UInt32,
        lastPlayedDate: Date?,
        lastSkippedDate: Date?,
        dateAdded: Date?,
        durationMs: UInt32,
        bitRate: UInt32,
        hasBeenPlayed: Bool,
        rating: UInt8 = 0,
        suggestionFlag: UInt16 = 0,
        trackNumber: UInt16 = 0,
        discNumber: UInt16 = 0
    ) {
        self.persistentID = persistentID
        self.name = name
        self.artist = artist
        self.album = album
        self.genre = genre
        self.filePath = filePath
        self.playCount = playCount
        self.skipCount = skipCount
        self.lastPlayedDate = lastPlayedDate
        self.lastSkippedDate = lastSkippedDate
        self.dateAdded = dateAdded
        self.durationMs = durationMs
        self.bitRate = bitRate
        self.hasBeenPlayed = hasBeenPlayed
        self.rating = rating
        self.suggestionFlag = suggestionFlag
        self.trackNumber = trackNumber
        self.discNumber = discNumber
    }

    public var persistentIDHex: String {
        String(format: "%016llX", persistentID)
    }

    public var description: String {
        "\(name) — \(artist) [\(playCount) plays]"
    }
}

/// A playlist or playlist folder from the Apple Music library.
public struct Playlist: Sendable, Identifiable, Hashable {
    public var id: UInt64 { persistentID }

    public let persistentID: UInt64
    /// The folder this playlist sits in (nil = top level).
    public let parentID: UInt64?
    public let name: String
    public let isFolder: Bool
    /// Smart playlist (rule based). Its tracks are the ones Music.app
    /// last computed and saved.
    public let isSmart: Bool
    /// Music.app's built-in playlists: 0 = user playlist or folder,
    /// 4 = Music, 19 = Purchased, 26 = Genius, 47 = Music Videos,
    /// 61 = Favourite Songs, 63/64/65 = hidden/TV/Downloaded.
    public let distinguishedKind: UInt8
    /// Track persistent IDs in playlist order (may repeat a track).
    public let trackIDs: [UInt64]

    public init(
        persistentID: UInt64,
        parentID: UInt64?,
        name: String,
        isFolder: Bool,
        isSmart: Bool,
        distinguishedKind: UInt8,
        trackIDs: [UInt64]
    ) {
        self.persistentID = persistentID
        self.parentID = parentID
        self.name = name
        self.isFolder = isFolder
        self.isSmart = isSmart
        self.distinguishedKind = distinguishedKind
        self.trackIDs = trackIDs
    }

    /// Playlists Music.app shows in its sidebar's Playlists section:
    /// the user's own playlists and folders, plus Favourite Songs.
    public var isUserVisible: Bool {
        distinguishedKind == 0 || distinguishedKind == 61
    }
}

/// Everything read from a library file.
public struct MusicLibrary: Sendable {
    public let tracks: [Track]
    /// In Music.app's sidebar order.
    public let playlists: [Playlist]

    public init(tracks: [Track], playlists: [Playlist]) {
        self.tracks = tracks
        self.playlists = playlists
    }
}

/// Apple timestamps in .musicdb: seconds since 1904-01-01 00:00:00 in
/// *local wall-clock time* (the classic Mac convention), not UTC.
///
/// Verified against Music.app: a play at 23:53:29 local time (in a UTC+1
/// zone) is stored as 23:53:29 — reading it as UTC showed 00:53:29 the next day.
public enum AppleTimestamp {
    /// Seconds between 1904-01-01 and 1970-01-01.
    public static let epochOffset: TimeInterval = 2_082_844_800

    public static func toDate(_ value: UInt32, timeZone: TimeZone = .current) -> Date? {
        guard value != 0 else { return nil }
        // The wall-clock time, as if it were UTC…
        let wallClock = TimeInterval(value) - epochOffset
        // …minus the zone's offset at that moment (summer time aware).
        let firstGuess = Date(timeIntervalSince1970: wallClock)
        var offset = TimeInterval(timeZone.secondsFromGMT(for: firstGuess))
        var date = Date(timeIntervalSince1970: wallClock - offset)
        // Near a summer/winter time switch the guess can be on the other side
        let corrected = TimeInterval(timeZone.secondsFromGMT(for: date))
        if corrected != offset {
            offset = corrected
            date = Date(timeIntervalSince1970: wallClock - offset)
        }
        return date
    }

    public static func fromDate(_ date: Date, timeZone: TimeZone = .current) -> UInt32 {
        let wallClock = date.timeIntervalSince1970 + TimeInterval(timeZone.secondsFromGMT(for: date))
        return UInt32(max(0, Int(wallClock + epochOffset)))
    }
}

/// Summary statistics for the library.
public struct LibraryStats: Sendable {
    public let totalTracks: Int
    public let playedTracks: Int
    public let totalPlays: UInt64
    public let maxPlayCount: UInt32
    public let maxPlayCountTrack: String

    public init(
        totalTracks: Int,
        playedTracks: Int,
        totalPlays: UInt64,
        maxPlayCount: UInt32,
        maxPlayCountTrack: String
    ) {
        self.totalTracks = totalTracks
        self.playedTracks = playedTracks
        self.totalPlays = totalPlays
        self.maxPlayCount = maxPlayCount
        self.maxPlayCountTrack = maxPlayCountTrack
    }
}

import Foundation

/// Parses the decompressed .musicdb section data into a library of tracks.
public enum MusicDbParser {

    // MARK: - Boma subtypes

    private enum BomaSubtype: UInt32 {
        case trackNumerics = 0x0001
        case name = 0x0002
        case album = 0x0003
        case artist = 0x0004
        case genre = 0x0005
        case kind = 0x0006
        case comment = 0x0008
        case filePath = 0x000B
        case trackPlaysSkips = 0x0017
        case albumArtist = 0x001B
    }

    // MARK: - Public API

    /// Parse tracks and playlists from a .musicdb file (decrypted once).
    public static func parseLibrary(fromFileAt path: String) throws -> MusicLibrary {
        let fileData = try Data(contentsOf: URL(fileURLWithPath: path))
        let (_, payload) = try MusicDbCrypto.decryptAndDecompress(fileData)
        let tracks = try parseTracks(fromPayload: payload)
        // A damaged playlist section must not cost the tracks
        let playlists = (try? parsePlaylists(fromPayload: payload)) ?? []
        return MusicLibrary(tracks: tracks, playlists: playlists)
    }

    /// Parse all tracks from a .musicdb file.
    public static func parseTracks(fromFileAt path: String) throws -> [Track] {
        let fileData = try Data(contentsOf: URL(fileURLWithPath: path))
        let (_, payload) = try MusicDbCrypto.decryptAndDecompress(fileData)
        return try parseTracks(fromPayload: payload)
    }

    /// Parse all tracks from already-decompressed section data.
    ///
    /// Every read is bounds-checked: a truncated or partially written file
    /// (e.g. read while Music.app is saving) yields the tracks parsed so far
    /// instead of crashing.
    public static func parseTracks(fromPayload payload: Data) throws -> [Track] {
        guard let ltmaRange = payload.range(of: Data("ltma".utf8)) else {
            throw MusicDbError.invalidSection("ltma not found")
        }
        let ltmaPos = ltmaRange.lowerBound - payload.startIndex
        return try payload.withUnsafeBytes { raw in
            try parseTracks(ByteReader(raw), ltmaPos: ltmaPos)
        }
    }

    private static func parseTracks(_ r: ByteReader, ltmaPos: Int) throws -> [Track] {
        guard r.has(ltmaPos, 12) else {
            throw MusicDbError.invalidSection("ltma header truncated")
        }
        let trackCount = Int(r.u32(ltmaPos + 8))
        var pos = ltmaPos + 92 // skip ltma header

        var tracks: [Track] = []
        tracks.reserveCapacity(min(trackCount, 1_000_000))

        for _ in 0..<trackCount {
            // itma header: fields used below extend to offset 65
            guard r.has(pos, 66), r.tag(at: pos, is: Tag.itma) else { break }

            let headerSize = Int(r.u32(pos + 4))
            let totalSize = Int(r.u32(pos + 8))
            let bomaCount = Int(r.u32(pos + 12))
            let persistentID = r.u64(pos + 16)
            let hasBeenPlayed = r.u8(pos + 31) == 1
            let suggestionFlag = r.u16(pos + 62)
            let rating = r.u8(pos + 65)
            guard totalSize > 0 else { break }
            // Track/disc numbers sit further into the header (verified against
            // Music.app's values for every track of a large library)
            let hasNumbers = headerSize >= 162 && r.has(pos, 162)
            let discNumber = hasNumbers ? r.u16(pos + 84) : 0
            let trackNumber = hasNumbers ? r.u16(pos + 160) : 0

            var name = ""
            var artist = ""
            var album = ""
            var genre = ""
            var filePath: String?
            var playCount: UInt32 = 0
            var skipCount: UInt32 = 0
            var lastPlayedDate: Date?
            var lastSkippedDate: Date?
            var dateAdded: Date?
            var durationMs: UInt32 = 0
            var bitRate: UInt32 = 0

            // Walk boma children
            var bpos = pos + headerSize
            for _ in 0..<bomaCount {
                guard r.has(bpos, 20), r.tag(at: bpos, is: Tag.boma) else { break }

                let bomaTotalSize = Int(r.u32(bpos + 8))
                guard bomaTotalSize >= 20, r.has(bpos, bomaTotalSize) else { break }
                let subtype = r.u32(bpos + 12)
                let body = r.sub(bpos + 20, bomaTotalSize - 20)

                switch BomaSubtype(rawValue: subtype) {
                case .name:
                    name = parseString(body)
                case .artist:
                    artist = parseString(body)
                case .album:
                    album = parseString(body)
                case .genre:
                    genre = parseString(body)
                case .filePath:
                    filePath = parseFilePath(body)
                case .trackPlaysSkips:
                    if body.count >= 36 {
                        lastPlayedDate = AppleTimestamp.toDate(body.u32(8))
                        playCount = body.u32(12)
                        lastSkippedDate = AppleTimestamp.toDate(body.u32(28))
                        skipCount = body.u32(32)
                    }
                case .trackNumerics:
                    if body.count >= 160 {
                        dateAdded = AppleTimestamp.toDate(body.u32(92))
                        durationMs = body.u32(156)
                        bitRate = body.u32(88)
                    }
                default:
                    break
                }

                bpos += bomaTotalSize
            }

            tracks.append(Track(
                persistentID: persistentID,
                name: name,
                artist: artist,
                album: album,
                genre: genre,
                filePath: filePath,
                playCount: playCount,
                skipCount: skipCount,
                lastPlayedDate: lastPlayedDate,
                lastSkippedDate: lastSkippedDate,
                dateAdded: dateAdded,
                durationMs: durationMs,
                bitRate: bitRate,
                hasBeenPlayed: hasBeenPlayed,
                rating: rating,
                suggestionFlag: suggestionFlag,
                trackNumber: trackNumber,
                discNumber: discNumber
            ))

            pos += totalSize
        }

        return tracks
    }

    // MARK: - Playlists

    /// Parse every playlist and folder (the "lPma" section) except the
    /// library's master list. Bounds-checked like the track parser.
    ///
    /// Layout (verified against Music.app's AppleScript view of a library with
    /// nested folders, smart and regular playlists): each "lpma" record header holds the persistent ID at 30, a
    /// folder flag at 49, the parent folder ID at 50 and the built-in kind at
    /// 79. It is followed by boma children: 0xC8 name, 0xC9 smart rules, and
    /// one 0xDA ("IPfa") per item, whose track persistent ID is at body
    /// offset 16. The master list stores its items as 0xCE instead.
    public static func parsePlaylists(fromPayload payload: Data) throws -> [Playlist] {
        guard let range = payload.range(of: Data("lPma".utf8)) else {
            throw MusicDbError.invalidSection("lPma not found")
        }
        let listPos = range.lowerBound - payload.startIndex
        return payload.withUnsafeBytes { raw in
            parsePlaylists(ByteReader(raw), listPos: listPos)
        }
    }

    private static func parsePlaylists(_ r: ByteReader, listPos: Int) -> [Playlist] {
        guard r.has(listPos, 12) else { return [] }
        let listHeaderSize = Int(r.u32(listPos + 4))
        let count = Int(r.u32(listPos + 8))
        var pos = listPos + listHeaderSize
        var playlists: [Playlist] = []

        for _ in 0..<count {
            guard r.has(pos, 80), r.tag(at: pos, is: Tag.lpma) else { break }
            let headerSize = Int(r.u32(pos + 4))
            let totalSize = Int(r.u32(pos + 8))
            guard headerSize >= 80, totalSize >= headerSize, r.has(pos, totalSize) else { break }

            let persistentID = r.u64(pos + 30)
            let isFolder = r.u8(pos + 49) == 1
            let parentID = r.u64(pos + 50)
            let kind = r.u8(pos + 79)

            var name = ""
            var isSmart = false
            var isMaster = false
            var trackIDs: [UInt64] = []
            var bpos = pos + headerSize
            let end = pos + totalSize
            while bpos < end, r.has(bpos, 20), r.tag(at: bpos, is: Tag.boma) {
                let bomaSize = Int(r.u32(bpos + 8))
                guard bomaSize >= 20, bpos + bomaSize <= end else { break }
                switch r.u32(bpos + 12) {
                case 0xC8:
                    name = parseString(r.sub(bpos + 20, bomaSize - 20))
                case 0xC9:
                    isSmart = true
                case 0xCE:
                    isMaster = true
                case 0xDA:
                    if bomaSize >= 44 { trackIDs.append(r.u64(bpos + 36)) }
                default:
                    break
                }
                bpos += bomaSize
            }

            if !isMaster {
                playlists.append(Playlist(
                    persistentID: persistentID,
                    parentID: parentID == 0 ? nil : parentID,
                    name: name,
                    isFolder: isFolder,
                    isSmart: isSmart,
                    distinguishedKind: kind,
                    trackIDs: trackIDs
                ))
            }
            pos += totalSize
        }
        return playlists
    }

    /// Compute library statistics from parsed tracks.
    public static func computeStats(_ tracks: [Track]) -> LibraryStats {
        let played = tracks.filter { $0.playCount > 0 }
        let totalPlays = tracks.reduce(UInt64(0)) { $0 + UInt64($1.playCount) }
        let maxTrack = tracks.max { $0.playCount < $1.playCount }

        return LibraryStats(
            totalTracks: tracks.count,
            playedTracks: played.count,
            totalPlays: totalPlays,
            maxPlayCount: maxTrack?.playCount ?? 0,
            maxPlayCountTrack: maxTrack?.name ?? ""
        )
    }

    // MARK: - String parsing

    /// Parse a boma string payload (BomaStringSection format).
    /// Layout: [0:4]encoding [4:8]byteLen [8:12]counter [12:16]unk [16:]stringBytes
    private static func parseString(_ payload: ByteReader) -> String {
        guard payload.count >= 16 else { return "" }
        let encoding = payload.u32(0)
        let byteLen = Int(payload.u32(4))
        guard payload.has(16, byteLen) else { return "" }

        let stringBytes = payload.sub(16, byteLen).bytes
        if encoding == 1 {
            // UTF-16LE
            return String(bytes: stringBytes, encoding: .utf16LittleEndian) ?? ""
        } else {
            // UTF-8
            return String(bytes: stringBytes, encoding: .utf8) ?? ""
        }
    }

    /// Parse a file path from boma subtype 0x000B.
    /// The path is a UTF-8 string, sometimes wrapped in a string section header.
    private static func parseFilePath(_ payload: ByteReader) -> String? {
        // Try direct UTF-8 first (raw string)
        if let direct = String(bytes: payload.bytes, encoding: .utf8),
           direct.hasPrefix("file://") || direct.hasPrefix("/") {
            return direct
        }

        // Try as BomaStringSection
        if payload.count >= 16 {
            let encoding = payload.u32(0)
            let byteLen = Int(payload.u32(4))
            if payload.has(16, byteLen) {
                let stringBytes = payload.sub(16, byteLen).bytes
                let result = encoding == 1
                    ? String(bytes: stringBytes, encoding: .utf16LittleEndian)
                    : String(bytes: stringBytes, encoding: .utf8)
                if let result = result, result.hasPrefix("file://") || result.hasPrefix("/") {
                    return result
                }
            }
        }

        // Fallback: search for "file://" in raw bytes, up to a null terminator
        let data = Data(payload.bytes)
        if let range = data.range(of: Data("file://".utf8)) {
            let tail = data[range.lowerBound...]
            let end = tail.firstIndex(of: 0) ?? data.endIndex
            return String(data: data[range.lowerBound..<end], encoding: .utf8)
        }

        return nil
    }
}

// MARK: - Byte reader

private enum Tag {
    static let itma = Array("itma".utf8)
    static let boma = Array("boma".utf8)
    static let lpma = Array("lpma".utf8)
}

/// Bounds-aware little-endian reader over a byte buffer.
/// Reads straight from memory — no per-field `Data` allocations.
private struct ByteReader {
    let bytes: UnsafeRawBufferPointer

    init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    var count: Int { bytes.count }

    /// True if `length` bytes starting at `offset` lie inside the buffer.
    func has(_ offset: Int, _ length: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= count - length
    }

    func u8(_ offset: Int) -> UInt8 { bytes[offset] }
    func u16(_ offset: Int) -> UInt16 { UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    func u32(_ offset: Int) -> UInt32 { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    func u64(_ offset: Int) -> UInt64 { UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }

    func tag(at offset: Int, is tag: [UInt8]) -> Bool {
        has(offset, tag.count) && tag.indices.allSatisfy { bytes[offset + $0] == tag[$0] }
    }

    /// A reader over a sub-range (caller checks bounds with `has`).
    func sub(_ offset: Int, _ length: Int) -> ByteReader {
        ByteReader(UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + length]))
    }
}

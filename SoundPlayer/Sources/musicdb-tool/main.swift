import Foundation
import MusicDbParser

// MARK: - CLI tool for testing the MusicDb parser
//
// Usage:
//   musicdb-tool stats <path-to-Library.musicdb>
//   musicdb-tool top <path-to-Library.musicdb> [n]
//   musicdb-tool search <path-to-Library.musicdb> <query>
//   musicdb-tool track <path-to-Library.musicdb> <persistent-id-hex>
//   musicdb-tool write-test <path-to-Library.musicdb> <output-path>

let args = CommandLine.arguments

func printUsage() {
    print("""
    musicdb-tool — Apple Music library parser

    Usage:
      musicdb-tool stats <library.musicdb>           Show library statistics
      musicdb-tool top <library.musicdb> [n]         Show top n most-played tracks
      musicdb-tool search <library.musicdb> <query>  Search tracks by name/artist
      musicdb-tool track <library.musicdb> <hex-id>  Show one track by persistent ID
      musicdb-tool write-test <in> <out>             Round-trip write test

    """)
}

guard args.count >= 2 else {
    printUsage()
    exit(1)
}

let command = args[1]

switch command {
case "stats":
    guard args.count >= 3 else { printUsage(); exit(1) }
    let path = args[2]
    print("Parsing \(path)...")
    let start = Date()
    let tracks = try MusicDbParser.parseTracks(fromFileAt: path)
    let elapsed = Date().timeIntervalSince(start)
    let stats = MusicDbParser.computeStats(tracks)

    print("""
    
    Library Statistics
    ==================
    Total tracks:    \(stats.totalTracks)
    Played tracks:   \(stats.playedTracks) (\(String(format: "%.1f", Double(stats.playedTracks) / Double(stats.totalTracks) * 100))%)
    Total plays:     \(stats.totalPlays)
    Most played:     \(stats.maxPlayCountTrack) (\(stats.maxPlayCount) plays)
    Parse time:      \(String(format: "%.2f", elapsed))s

    """)

case "top":
    guard args.count >= 3 else { printUsage(); exit(1) }
    let path = args[2]
    let n = args.count >= 4 ? Int(args[3]) ?? 10 : 10
    let tracks = try MusicDbParser.parseTracks(fromFileAt: path)
    let sorted = tracks.sorted { $0.playCount > $1.playCount }

    print("\nTop \(n) most played:")
    print(String(repeating: "-", count: 70))
    for (i, track) in sorted.prefix(n).enumerated() {
        let dateStr = track.lastPlayedDate.map {
            DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .none)
        } ?? "never"
        print(String(format: "%3d. %5d plays  %@ — %@  (last: %@)", i + 1, track.playCount, track.name, track.artist, dateStr))
    }
    print("")

case "search":
    guard args.count >= 4 else { printUsage(); exit(1) }
    let path = args[2]
    let query = args[3].lowercased()
    let tracks = try MusicDbParser.parseTracks(fromFileAt: path)
    let matches = tracks.filter {
        $0.name.lowercased().contains(query) ||
        $0.artist.lowercased().contains(query) ||
        $0.album.lowercased().contains(query)
    }

    print("\n\(matches.count) matches for '\(query)':")
    print(String(repeating: "-", count: 70))
    for track in matches.prefix(30) {
        print("  \(track.name) — \(track.artist) [\(track.playCount) plays]  \(track.persistentIDHex)")
    }
    if matches.count > 30 {
        print("  ... and \(matches.count - 30) more")
    }
    print("")

case "track":
    guard args.count >= 4 else { printUsage(); exit(1) }
    let path = args[2]
    let hexID = args[3].uppercased()
    guard let pid = UInt64(hexID, radix: 16) else {
        print("Invalid hex ID: \(hexID)")
        exit(1)
    }
    let tracks = try MusicDbParser.parseTracks(fromFileAt: path)
    guard let track = tracks.first(where: { $0.persistentID == pid }) else {
        print("Track not found: \(hexID)")
        exit(1)
    }

    let df = DateFormatter()
    df.dateStyle = .medium
    df.timeStyle = .medium

    print("""

    Track Details
    =============
    Name:          \(track.name)
    Artist:        \(track.artist)
    Album:         \(track.album)
    Genre:         \(track.genre)
    Persistent ID: \(track.persistentIDHex)
    Play count:    \(track.playCount)
    Skip count:    \(track.skipCount)
    Last played:   \(track.lastPlayedDate.map { df.string(from: $0) } ?? "never")
    Last skipped:  \(track.lastSkippedDate.map { df.string(from: $0) } ?? "never")
    Date added:    \(track.dateAdded.map { df.string(from: $0) } ?? "unknown")
    Duration:      \(track.durationMs / 1000)s
    Bit rate:      \(track.bitRate) kbps
    Played flag:   \(track.hasBeenPlayed)
    File:          \(track.filePath ?? "unknown")

    """)

case "write-test":
    guard args.count >= 4 else { printUsage(); exit(1) }
    let inputPath = args[2]
    let outputPath = args[3]

    print("Reading \(inputPath)...")
    let fileData = try Data(contentsOf: URL(fileURLWithPath: inputPath))
    let (header, payload) = try MusicDbCrypto.decryptAndDecompress(fileData)
    print("  Decompressed payload: \(payload.count) bytes")

    // Find first track's plays/skips boma and bump play count
    var modified = payload
    guard let ltmaRange = modified.range(of: Data("ltma".utf8)) else {
        print("ltma not found"); exit(1)
    }
    let pos = ltmaRange.lowerBound + 92
    let headerSize = Int(MusicDbCrypto.readU32(modified, at: pos + 4))
    let bomaCount = Int(MusicDbCrypto.readU32(modified, at: pos + 12))

    var bpos = pos + headerSize
    var modified3 = false
    for _ in 0..<bomaCount {
        let bomaTotalSize = Int(MusicDbCrypto.readU32(modified, at: bpos + 8))
        let subtype = MusicDbCrypto.readU32(modified, at: bpos + 12)
        if subtype == 0x0017 {
            // payload starts at bpos+20; play count at payload+12 = bpos+32
            let oldCount = MusicDbCrypto.readU32(modified, at: bpos + 32)
            let newCount: UInt32 = 42
            let appleNow = AppleTimestamp.fromDate(Date())
            modified.replaceSubrange(bpos + 32..<bpos + 36, with: withUnsafeBytes(of: newCount.littleEndian) { Data($0) })
            modified.replaceSubrange(bpos + 28..<bpos + 32, with: withUnsafeBytes(of: appleNow.littleEndian) { Data($0) })
            modified[pos + 31] = 1 // has_been_played flag
            print("  Modified track: play count \(oldCount) -> \(newCount)")
            modified3 = true
            break
        }
        bpos += bomaTotalSize
    }
    guard modified3 else { print("No 0x0017 boma found"); exit(1) }

    print("Recompressing and re-encrypting...")
    let newFileData = try MusicDbCrypto.compressAndEncrypt(header: header, payload: modified)
    try newFileData.write(to: URL(fileURLWithPath: outputPath))
    print("  Written: \(outputPath) (\(newFileData.count) bytes)")

    // Verify round-trip
    print("Verifying round-trip...")
    let (_, verifyPayload) = try MusicDbCrypto.decryptAndDecompress(newFileData)
    let tracks = try MusicDbParser.parseTracks(fromPayload: verifyPayload)
    if let first = tracks.first {
        print("  First track after round-trip: \(first.name) — \(first.playCount) plays")
        if first.playCount == 42 {
            print("  ROUND-TRIP SUCCESS")
        } else {
            print("  ROUND-TRIP FAILED: expected 42, got \(first.playCount)")
            exit(1)
        }
    }

default:
    printUsage()
    exit(1)
}

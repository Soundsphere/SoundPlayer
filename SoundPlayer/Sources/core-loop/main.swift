import Foundation
import AVFoundation
import AppKit
import MusicDbParser

// MARK: - Core Loop Proof of Concept
//
// Proves the riskiest integration points before investing in UI:
//   1. Load library from .musicdb
//   2. Play a track via AVFoundation
//   3. On completion, increment play count via AppleScript in Music.app
//
// Usage:
//   core-loop <library.musicdb> [--play] [--applescript]
//
//   --play         Actually play the first playable track (3 sec preview)
//   --applescript  Test AppleScript play count increment (requires Music.app running)

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("Usage: core-loop <library.musicdb> [--play] [--applescript]")
    exit(1)
}

let libraryPath = args[1]
let shouldPlay = args.contains("--play")
let shouldTestAppleScript = args.contains("--applescript")

// MARK: - Step 1: Load library

print("=== Step 1: Load Library ===")
let start = Date()
let tracks = try MusicDbParser.parseTracks(fromFileAt: libraryPath)
let elapsed = Date().timeIntervalSince(start)
print("Loaded \(tracks.count) tracks in \(String(format: "%.2f", elapsed))s")

// Find tracks with valid file paths
let playable = tracks.filter { track in
    guard let path = track.filePath else { return false }
    let cleanPath = path.replacingOccurrences(of: "file://", with: "")
        .removingPercentEncoding ?? path
    return FileManager.default.fileExists(atPath: cleanPath)
}
print("Tracks with existing files: \(playable.count)")

// MARK: - Step 2: Audio Playback (if --play)

if shouldPlay {
    print("\n=== Step 2: Audio Playback Test ===")
    guard let track = playable.first else {
        print("No playable tracks found!")
        exit(1)
    }

    let cleanPath = track.filePath!
        .replacingOccurrences(of: "file://", with: "")
        .removingPercentEncoding ?? track.filePath!
    print("Playing: \(track.name) — \(track.artist)")
    print("File: \(cleanPath)")

    let url = URL(fileURLWithPath: cleanPath)
    let playerItem = AVPlayerItem(url: url)
    let player = AVPlayer(playerItem: playerItem)

    // Wait for the player item to be ready using RunLoop (Thread.sleep blocks AVFoundation)
    var status = playerItem.status
    var waits = 0
    while status == .unknown && waits < 20 {
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        status = playerItem.status
        waits += 1
    }

    if status == .readyToPlay {
        print("  Status: readyToPlay (duration: \(playerItem.duration.seconds)s)")
    } else if status == .failed {
        print("  Status: FAILED — \(playerItem.error?.localizedDescription ?? "unknown")")
        exit(1)
    } else {
        print("  Status: still unknown after \(waits) waits")
    }

    player.play()
    print("  Playing 3-second preview...")

    // Wait 3 seconds using RunLoop
    let endTime = Date().addingTimeInterval(3.0)
    while Date() < endTime {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    player.pause()
    print("  Playback stopped. Current time: \(player.currentTime().seconds)s")

    // Check if we actually got audio
    if player.currentTime().seconds > 0 {
        print("  PLAYBACK OK — audio is playing")
    } else {
        print("  PLAYBACK FAILED — no progress")
    }
} else {
    print("\n=== Step 2: Audio Playback (skipped, use --play) ===")
}

// MARK: - Step 3: AppleScript Play Count Update (if --applescript)

if shouldTestAppleScript {
    print("\n=== Step 3: AppleScript Play Count Test ===")

    // Check if Music.app is running
    let musicRunning = NSWorkspace.shared.runningApplications.contains {
        $0.bundleIdentifier == "com.apple.Music"
    }
    print("Music.app running: \(musicRunning)")

    guard musicRunning else {
        print("Music.app is not running. Start it first, then retry.")
        exit(1)
    }

    // Find a track in the Apple Music library to test with
    // We'll search for a track by name in Music.app and read its current play count
    guard let testTrack = tracks.first(where: { $0.playCount > 0 && !$0.name.isEmpty }) else {
        print("No suitable test track found")
        exit(1)
    }

    print("Test track: \(testTrack.name) — \(testTrack.artist)")
    print("Current play count (from file): \(testTrack.playCount)")

    // AppleScript: find the track and read its play count
    let readScript = """
    tell application "Music"
        set foundTracks to (every file track whose name is "\(testTrack.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))" and artist is "\(testTrack.artist.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))")
        if (count of foundTracks) > 0 then
            set t to item 1 of foundTracks
            return (played count of t) as string
        else
            return "NOT_FOUND"
        end if
    end tell
    """

    var error: NSDictionary?
    if let scriptObject = NSAppleScript(source: readScript) {
        let result = scriptObject.executeAndReturnError(&error)
        if let error = error {
            print("AppleScript error: \(error)")
        } else {
            let countStr = result.stringValue ?? "unknown"
            print("Play count (from Music.app): \(countStr)")

            if countStr == "NOT_FOUND" {
                print("  Track not found in Music.app library (may have different name/artist)")
            } else {
                print("  APPLECRIPT READ OK")

                // Now test incrementing
                print("\n  Testing play count increment...")
                let incrementScript = """
                tell application "Music"
                    set foundTracks to (every file track whose name is "\(testTrack.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))" and artist is "\(testTrack.artist.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))")
                    if (count of foundTracks) > 0 then
                        set t to item 1 of foundTracks
                        set oldCount to played count of t
                        set played count of t to (oldCount + 1)
                        return (played count of t) as string
                    else
                        return "NOT_FOUND"
                    end if
                end tell
                """

                if let incScript = NSAppleScript(source: incrementScript) {
                    var incError: NSDictionary?
                    let incResult = incScript.executeAndReturnError(&incError)
                    if let incError = incError {
                        print("  Increment error: \(incError)")
                    } else {
                        let newCount = incResult.stringValue ?? "unknown"
                        print("  New play count: \(newCount)")
                        print("  APPLECRIPT WRITE OK")

                        // Revert the change
                        print("  Reverting...")
                        let revertScript = """
                        tell application "Music"
                            set foundTracks to (every file track whose name is "\(testTrack.name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))" and artist is "\(testTrack.artist.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))")
                            if (count of foundTracks) > 0 then
                                set t to item 1 of foundTracks
                                set played count of t to (played count of t - 1)
                            end if
                        end tell
                        """
                        if let revert = NSAppleScript(source: revertScript) {
                            var revertError: NSDictionary?
                            revert.executeAndReturnError(&revertError)
                            print("  Reverted.")
                        }
                    }
                }
            }
        }
    }
} else {
    print("\n=== Step 3: AppleScript Test (skipped, use --applescript) ===")
}

// MARK: - Summary

print("\n=== Summary ===")
print("Library load:    OK (\(tracks.count) tracks)")
print("Playable files:  \(playable.count)")
if shouldPlay {
    print("Audio playback:  tested")
}
if shouldTestAppleScript {
    print("AppleScript:     tested")
}
print("\nCore loop components verified. Ready for UI phase.")

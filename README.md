# SoundPlayer

A lightweight macOS music player for your Apple Music library. It plays your local files with its own player and keeps Music.app up to date: play counts, last-played dates and star ratings are written back to Music, so your library stays the single source of truth.

I got fed up with how Apple Music looks nowadays, and I still miss the simple iTunes interface. So I told Claude to code me an app to my specifications, and this is the result: a library on the left, a column browser for genre, artist and album, a plain track list, and the playback controls on top.

## Features

- **Reads your Music library directly**: tracks, playlists and playlist folders, including smart playlists, straight from `Library.musicdb`. Music.app doesn't need to be open to browse.
- **Syncs back to Music**: a play is counted when a track finishes naturally (not when you skip or seek past the end). Ratings you set in SoundPlayer appear in Music right away.
- **Gapless playback** with shuffle, repeat (all/one) and a **Play Next** queue you can reorder by drag and drop.
- **Browse** by genre, artist and album in a column browser, with case- and accent-insensitive search.
- **Up Next** in the sidebar, with cover art.
- **Bass Boost** EQ toggle, for headphones that need it.
- Media keys and Now Playing integration; **Space** pauses and resumes.
- Reloads automatically when Music.app changes the library.
- Optional blurred album-artwork background behind the playback controls.

## Requirements

- macOS 14 (Sonoma) or later
- A Mac with Apple Silicon (M1 or newer) for the downloadable app; Intel Macs can build it from source
- An Apple Music library with locally stored files (streamed-only tracks can't be played)

## Installing

1. Download `SoundPlayer.zip` from the [latest release](../../releases/latest) and double-click it to unzip.
2. Drag **SoundPlayer** into your **Applications** folder.
3. Open it. macOS will say it can't verify the app and offer only **Done** or **Move to Trash**: click **Done**.
4. Open **System Settings → Privacy & Security**, scroll down to the message about SoundPlayer and click **Open Anyway**. Confirm with your password or Touch ID.
5. Open SoundPlayer again and click **Open** in the dialog. From now on it opens normally.

### Why the warning?

macOS only opens downloaded apps without a warning if they're signed with a paid Apple Developer ID and checked ("notarised") by Apple. SoundPlayer is a free hobby project and isn't, so macOS asks you to confirm once. If you'd rather not trust a prebuilt download, build it yourself from the source (see below); then no warning appears.

If you're comfortable with the Terminal, you can instead remove the download flag after moving the app to Applications:

```sh
xattr -dr com.apple.quarantine /Applications/SoundPlayer.app
```

## Building

Requires Xcode 15 or later.

1. Open `SoundPlayerApp/SoundPlayer.xcodeproj` in Xcode.
2. Select the **SoundPlayer** scheme and build (⌘B) or run (⌘R).

To build a release copy from the command line without a developer account (ad-hoc signed):

```sh
xcodebuild -project SoundPlayerApp/SoundPlayer.xcodeproj -scheme SoundPlayer \
  -configuration Release -derivedDataPath build \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM=""
```

The app is then at `build/Build/Products/Release/SoundPlayer.app`.

## First launch

- SoundPlayer opens Music's default library (`~/Music/Music/Music Library.musiclibrary`). To use another one, open **Settings** (⌘,) or **File → Load Library…** (⌘O).
- The first time it syncs a play count or rating, macOS asks whether SoundPlayer may control Music. Allow it, or nothing will be written back. You can change this later in **System Settings → Privacy & Security → Automation**.

## How it works

SoundPlayer never writes to the library file itself. It **reads** `Library.musicdb` (decrypting and decompressing it) to get tracks and playlists, and it **writes** every change through Music.app via AppleScript, matching tracks by their persistent ID. Music.app then saves the library, and SoundPlayer picks up the new file automatically.

As a result:

- Music.app opens in the background when a play count or rating needs to be synced.
- Smart playlists show the contents Music last saved; they update once Music saves the library.

## Project layout

| Path | Contents |
| --- | --- |
| `SoundPlayerApp/` | The SwiftUI app: player, library browser, sidebar, settings, equalizer |
| `SoundPlayer/` | Swift package with the `MusicDbParser` library (reads `Library.musicdb`) |
| `SoundPlayer/Sources/musicdb-tool` | Command-line tool to inspect a library: stats, top tracks, search |
| `SoundPlayer/Sources/core-loop` | Early proof of concept: load → play → sync a play count |

## Disclaimer

The `.musicdb` format is undocumented; SoundPlayer's reader is based on reverse engineering and may break with future versions of Music.app. SoundPlayer only reads that file, but it does change play counts, dates and ratings through Music. **Keep a backup of your library.** This project is not affiliated with or endorsed by Apple.

## Credits

Built with [Claude Code](https://claude.com/claude-code) to the specifications of Soundsphere.

## License

[MIT](LICENSE)

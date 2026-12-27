import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// SoundPlayer → Settings… (⌘,)
/// UserDefaults keys for appearance settings.
enum AppearanceKey {
    static let artworkBackground = "artworkBackground"
}

struct SettingsView: View {
    @EnvironmentObject var playerModel: PlayerModel
    @AppStorage(AppearanceKey.artworkBackground) private var artworkBackground = true

    var body: some View {
        Form {
            Section {
                LabeledContent("Location") {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(displayPath)
                            .font(.system(size: 12))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                        Text(libraryStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Button("Show in Finder", action: showInFinder)
                        .disabled(playerModel.libraryPath == nil)
                    Spacer()
                    Button("Use Default") {
                        Task { await playerModel.loadLibrary(from: PlayerModel.defaultLibraryPath) }
                    }
                    .disabled(isDefault || !FileManager.default.fileExists(atPath: PlayerModel.defaultLibraryPath))
                    .help(PlayerModel.defaultLibraryPath)
                    Button("Choose…") { LibraryPicker.present(for: playerModel) }
                }
            } header: {
                Text("Music Library")
            } footer: {
                Text("SoundPlayer reads this library to show your tracks. Play counts, play dates and ratings are written through the Music app, to the library Music itself has open.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Section("Appearance") {
                Toggle("Album artwork behind the playback controls", isOn: $artworkBackground)
                    .help("Off: the playback controls sit on the plain window background")
            }
        }
        .formStyle(.grouped)
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The .musiclibrary package if the file sits in one (as Finder shows it).
    private var displayPath: String {
        guard let path = playerModel.libraryPath else { return "None selected" }
        let url = URL(fileURLWithPath: path)
        let shown = url.deletingLastPathComponent().pathExtension == "musiclibrary" ? url.deletingLastPathComponent() : url
        return (shown.path as NSString).abbreviatingWithTildeInPath
    }

    private var libraryStatus: String {
        if playerModel.isLoadingLibrary { return "Loading…" }
        guard playerModel.libraryPath != nil else { return "No library loaded" }
        return "\(playerModel.library.count.formatted()) tracks"
    }

    private var isDefault: Bool {
        playerModel.libraryPath == PlayerModel.defaultLibraryPath
    }

    private func showInFinder() {
        guard let path = playerModel.libraryPath else { return }
        let url = URL(fileURLWithPath: path)
        let package = url.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([package.pathExtension == "musiclibrary" ? package : url])
    }
}

/// The "choose a library" panel, shared by Settings and File → Load Library… (⌘O).
@MainActor
enum LibraryPicker {
    static func present(for player: PlayerModel) {
        let panel = NSOpenPanel()
        panel.title = "Choose Music Library"
        panel.message = "Choose a Music library (“….musiclibrary”) or its Library.musicdb file."
        panel.prompt = "Use Library"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "musiclibrary"),
            UTType(filenameExtension: "musicdb"),
        ].compactMap { $0 }
        if let current = player.libraryPath {
            // Start next to the current library
            let url = URL(fileURLWithPath: current).deletingLastPathComponent()
            panel.directoryURL = url.pathExtension == "musiclibrary" ? url.deletingLastPathComponent() : url
        } else {
            panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Music")
        }
        if panel.runModal() == .OK, let url = panel.url {
            Task { await player.chooseLibrary(at: url) }
        }
    }
}

import SwiftUI
import MusicDbParser

@main
struct SoundPlayer: App {
    @StateObject private var playerModel: PlayerModel
    @StateObject private var browser: LibraryBrowserModel

    init() {
        let player = PlayerModel()
        _playerModel = StateObject(wrappedValue: player)
        _browser = StateObject(wrappedValue: LibraryBrowserModel(playerModel: player))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(playerModel)
                .environmentObject(browser)
                .frame(minWidth: 900, minHeight: 600)
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About SoundPlayer") {
                    let centred = NSMutableParagraphStyle()
                    centred.alignment = .center
                    let credits = NSAttributedString(
                        string: "Vibe coded audio player to the specifications of Soundsphere",
                        attributes: [
                            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                            .foregroundColor: NSColor.labelColor,
                            .paragraphStyle: centred,
                        ]
                    )
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            CommandGroup(after: .newItem) {
                Button("Load Library...") {
                    LibraryPicker.present(for: playerModel)
                }
                .keyboardShortcut("o", modifiers: .command)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(playerModel)
        }
    }
}

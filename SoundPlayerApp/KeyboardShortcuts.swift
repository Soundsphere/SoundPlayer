import AppKit

/// Space bar = play/pause, anywhere in the main window.
///
/// Implemented as a local key monitor rather than a SwiftUI keyboard
/// shortcut, because a plain-Space shortcut would also swallow spaces typed
/// into the search field. Space is left alone while a text field is being
/// edited, and in panels/sheets (e.g. the Open dialog).
@MainActor
final class PlaybackKeyMonitor {
    private var monitor: Any?

    func start(player: PlayerModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak player] event in
            // Local monitors run on the main thread.
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let player,
                      Self.isPlainSpace(event),
                      Self.spaceIsFreeForPlayback(in: event.window) else { return false }
                // Without a loaded track nothing happens, but the key is
                // still consumed so the table doesn't beep.
                player.togglePlayPauseIfActive()
                return true
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Space with no modifiers, and not an auto-repeat from holding the key.
    static func isPlainSpace(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        return event.keyCode == 49 && modifiers.isEmpty && !event.isARepeat
    }

    /// False while typing in a text field, or when a panel, sheet or modal
    /// dialog is in front, so Space keeps its normal meaning there.
    static func spaceIsFreeForPlayback(in window: NSWindow?) -> Bool {
        guard let window,
              !(window is NSPanel),
              window.attachedSheet == nil,
              NSApp?.modalWindow == nil else { return false }
        // An NSText (the field editor) is first responder while a text field is edited
        return !(window.firstResponder is NSText)
    }
}

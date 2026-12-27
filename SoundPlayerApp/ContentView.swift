import SwiftUI
import CoreImage
import MusicDbParser

// MARK: - Main Content View (Rhythmbox-style layout)

struct ContentView: View {
    @EnvironmentObject var playerModel: PlayerModel
    @EnvironmentObject var browser: LibraryBrowserModel
    @State private var sidebarExpanded: Set<String> = ["Library", "Up Next", "Playlists"]
    @FocusState private var searchFocused: Bool
    /// Space bar = play/pause (see KeyboardShortcuts.swift)
    @State private var keyMonitor = PlaybackKeyMonitor()

    // All filtered/sorted lists live in LibraryBrowserModel and are cached
    // there; body only reads them, so re-rendering this view is cheap.

    var body: some View {
        VStack(spacing: 0) {
            mainArea
            Divider()
            LibraryStatusBar(summary: browser.summary, status: playerModel.statusMessage)
        }
        .background {
            // ⌘F jumps to the search field
            Button("Find") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .onAppear { keyMonitor.start(player: playerModel) }
        .onDisappear { keyMonitor.stop() }
        .task {
            // The library chosen last time (⌘O), or Music's default library
            await playerModel.loadSavedLibrary()
        }
    }

    /// Sidebar + album cover on the left; player, browser and tracks on the right.
    private var mainArea: some View {
        HStack(spacing: 0) {
            // Left column: sidebar on top, album cover pinned at bottom
            VStack(spacing: 0) {
                SidebarView(
                    searchText: $browser.searchText,
                    searchFocused: $searchFocused,
                    selectedSource: $browser.selectedSource,
                    expandedSections: $sidebarExpanded,
                    genres: browser.genres,
                    artists: browser.artists,
                    albums: browser.albums,
                    playlists: browser.playlistRows,
                    upNext: playerModel.upNext,
                    isShuffling: playerModel.isShuffling,
                    player: playerModel,
                    trackCount: playerModel.library.count,
                    equalizerPreset: $playerModel.equalizerPreset
                )
                .frame(maxHeight: .infinity)

                Divider()

                AlbumCoverView()
            }
            .frame(width: 220)

            Divider()

            // Right area: player bar on top, then browser, then tracks
            VStack(spacing: 0) {
                TopPlayerView()

                Divider()

                ColumnBrowserView(
                    genres: browser.browserGenres,
                    artists: browser.browserArtists,
                    albums: browser.browserAlbums,
                    selectedGenre: $browser.browserGenre,
                    selectedArtist: $browser.browserArtist,
                    selectedAlbum: $browser.browserAlbum,
                    onReset: { browser.clearBrowserSelection() }
                )

                Divider()

                TrackListView(
                    tracks: browser.sortedTracks,
                    sortOrder: $browser.sortOrder,
                    playingTrackID: playerModel.isPlaying ? playerModel.currentTrack?.persistentID : nil,
                    currentTrackID: playerModel.currentTrack?.persistentID,
                    isShuffling: playerModel.isShuffling,
                    playerModel: playerModel
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Top Player Bar (centred stack on a blurred-artwork backdrop)

struct TopPlayerView: View {
    @EnvironmentObject var playerModel: PlayerModel
    /// Settings → Appearance: blurred cover behind the controls, or plain.
    @AppStorage(AppearanceKey.artworkBackground) private var artworkBackground = true
    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        VStack(spacing: 3) {
            nowPlaying

            // Transport centred; volume pinned to the right edge
            transportControls
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) { volumeControl }

            PlaybackProgressRow(clock: playerModel.clock)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 7)
        .background {
            if artworkBackground {
                ArtworkBackdrop(artwork: playerModel.albumArtwork)
            } else {
                Color(NSColor.windowBackgroundColor)
            }
        }
        .clipped() // nothing of the backdrop outside the bar
        // Light text and glyphs on the dark backdrop, whatever the system
        // appearance; the plain background follows the system
        .environment(\.colorScheme, artworkBackground ? .dark : systemColorScheme)
    }

    /// Title, then "Artist · Album". Always two lines tall so the bar
    /// doesn't change height when playback starts or stops.
    private var nowPlaying: some View {
        VStack(spacing: 0) {
            Text(playerModel.currentTrack?.name ?? "Not Playing")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(playerModel.currentTrack == nil ? .secondary : .primary)
            Text(subtitle)
                .font(.system(size: 11))
                // White rather than the system grey: grey on a bright cover blends in
                .foregroundStyle(artworkBackground ? AnyShapeStyle(Color.white.opacity(0.8)) : AnyShapeStyle(.secondary))
        }
        .lineLimit(1)
        .truncationMode(.tail)
        // Subtle shadow so the white text stays readable on bright covers:
        // a tight one for crisp edges, a soft one to lift it off the background
        // (not needed on the plain background)
        .shadow(color: .black.opacity(artworkBackground ? 0.55 : 0), radius: 1, y: 0.5)
        .shadow(color: .black.opacity(artworkBackground ? 0.3 : 0), radius: 4, y: 1)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 150) // keep long titles clear of the volume control's column
    }

    private var subtitle: String {
        guard let track = playerModel.currentTrack else { return " " }
        return [track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var transportControls: some View {
        let hasTrack = playerModel.currentTrack != nil
        return HStack(spacing: 18) {
            toggleButton(
                "shuffle", isOn: playerModel.isShuffling,
                help: playerModel.isShuffling ? "Shuffle: on" : "Shuffle: off"
            ) { playerModel.isShuffling.toggle() }

            Button(action: { playerModel.playPrevious() }) {
                Image(systemName: "backward.fill").font(.system(size: 15))
            }
            .buttonStyle(PlayerButtonStyle(diameter: 30))
            .disabled(!hasTrack)
            .help("Previous")

            Button(action: { playerModel.togglePlayPause() }) {
                Image(systemName: playerModel.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17))
                    .offset(x: playerModel.isPlaying ? 0 : 1.5) // optical centring of the triangle
            }
            .buttonStyle(PlayerButtonStyle(diameter: 34, prominent: true))
            .disabled(!hasTrack)
            .help(playerModel.isPlaying ? "Pause" : "Play")

            Button(action: { playerModel.playNext() }) {
                Image(systemName: "forward.fill").font(.system(size: 15))
            }
            .buttonStyle(PlayerButtonStyle(diameter: 30))
            .disabled(!hasTrack)
            .help("Next")

            toggleButton(
                playerModel.repeatMode.icon, isOn: playerModel.repeatMode.isActive,
                help: "Repeat: \(playerModel.repeatMode.rawValue)"
            ) { playerModel.repeatMode = playerModel.repeatMode.next }
        }
    }

    /// Shuffle / repeat: dim when off; bright with a small dot underneath when on.
    private func toggleButton(_ symbol: String, isOn: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isOn ? .primary : .secondary)
                .overlay(alignment: .bottom) {
                    Circle()
                        .frame(width: 3, height: 3)
                        .offset(y: 7)
                        .opacity(isOn ? 1 : 0)
                }
        }
        .buttonStyle(PlayerButtonStyle(diameter: 28))
        .help(help)
    }

    private var volumeControl: some View {
        HStack(spacing: 7) {
            Image(systemName: playerModel.volume == 0 ? "speaker.slash.fill"
                  : playerModel.volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 16, alignment: .leading)
            HairlineSlider(
                value: Double(playerModel.volume),
                thickness: 3, activeThickness: 5,
                onChange: { playerModel.volume = Float($0) },
                onCommit: { playerModel.volume = Float($0) }
            )
            .frame(width: 84, height: 14)
        }
        .help("Volume")
    }
}

/// Round, monochrome player buttons: soft circle on hover, slight press effect.
struct PlayerButtonStyle: ButtonStyle {
    var diameter: CGFloat
    /// The play button: always shows a faint circle.
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        PlayerButtonBody(configuration: configuration, diameter: diameter, prominent: prominent)
    }
}

private struct PlayerButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let diameter: CGFloat
    let prominent: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .frame(width: diameter, height: diameter)
            .background(
                Circle().fill(Color.primary.opacity(
                    prominent ? (isHovered ? 0.24 : 0.14) : (isHovered ? 0.10 : 0)
                ))
            )
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(isEnabled ? 1 : 0.35)
            .onHover { isHovered = $0 && isEnabled }
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// A thin capsule slider that thickens and shows a knob while hovered or
/// dragged. Used for the progress bar and the volume.
struct HairlineSlider: View {
    /// 0...1
    let value: Double
    var thickness: CGFloat = 3
    var activeThickness: CGFloat = 6
    var isEnabled = true
    /// Continuously while dragging.
    let onChange: (Double) -> Void
    /// Once, when the drag ends.
    let onCommit: (Double) -> Void

    @State private var isHovered = false
    @State private var isDragging = false

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let active = isEnabled && (isHovered || isDragging)
            let height = active ? activeThickness : thickness
            let knob: CGFloat = 11
            let clamped = min(1, max(0, value))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.22))
                    .frame(height: height)
                Capsule()
                    .fill(Color.primary.opacity(isEnabled ? 0.9 : 0))
                    .frame(width: max(0, width * clamped), height: height)
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .offset(x: max(0, min(width - knob, width * clamped - knob / 2)))
                    .opacity(active ? 1 : 0)
            }
            .frame(width: width, height: geo.size.height)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard isEnabled else { return }
                        isDragging = true
                        onChange(min(1, max(0, drag.location.x / width)))
                    }
                    .onEnded { drag in
                        guard isEnabled else { return }
                        isDragging = false
                        onCommit(min(1, max(0, drag.location.x / width)))
                    }
            )
            .animation(.easeOut(duration: 0.15), value: active)
        }
    }
}

/// The current album cover, shrunk, blurred and darkened, filling the bar.
/// Prepared once per cover off the main thread and cross-faded on change;
/// without a cover a dark frosted material shows instead.
struct ArtworkBackdrop: View {
    let artwork: NSImage?

    @State private var blurred: NSImage?

    var body: some View {
        // The rectangle sets the size (exactly the bar); the cover is drawn in
        // an overlay and clipped to it, so its "fill" scaling can't spill out
        // over the views below.
        Rectangle()
            .fill(.regularMaterial)
            .overlay {
                if let blurred {
                    Image(nsImage: blurred)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .id(ObjectIdentifier(blurred))
                        .transition(.opacity)
                }
            }
            .overlay {
                // Keeps white text readable on bright covers
                LinearGradient(colors: [.black.opacity(0.22), .black.opacity(0.42)], startPoint: .top, endPoint: .bottom)
            }
            .clipped()
        .animation(.easeInOut(duration: 0.5), value: blurred.map(ObjectIdentifier.init))
        .task(id: artwork.map(ObjectIdentifier.init)) {
            guard let artwork, let source = artwork.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                blurred = nil
                return
            }
            let result = await Task.detached(priority: .utility) { Self.blur(source) }.value
            guard !Task.isCancelled else { return }
            blurred = result.map { NSImage(cgImage: $0, size: .zero) }
        }
    }

    /// Downscale to ~120 px, blur, lift saturation slightly. Shown scaled up,
    /// a small blurred image looks just as smooth and costs almost nothing.
    nonisolated static func blur(_ image: CGImage) -> CGImage? {
        let input = CIImage(cgImage: image)
        let scale = 120 / max(input.extent.width, input.extent.height)
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let output = small
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 7)
            .cropped(to: small.extent)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.35,
                kCIInputBrightnessKey: -0.04,
            ])
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(output, from: small.extent)
    }
}

// MARK: - Progress row (the only view observing PlaybackClock)

/// Elapsed time · hairline progress · total (or remaining) time.
struct PlaybackProgressRow: View {
    @ObservedObject var clock: PlaybackClock
    @EnvironmentObject var playerModel: PlayerModel

    @State private var isDragging = false
    @State private var dragValue: Double = 0
    /// Right-hand label: total length (false) or time remaining (true).
    /// Toggled by clicking it; remembered across launches.
    @AppStorage("showRemainingTime") private var showRemaining = false

    private var hasDuration: Bool { clock.duration > 0 }

    /// 0...1, following the mouse while dragging.
    private var fraction: Double {
        guard hasDuration else { return 0 }
        return isDragging ? dragValue : min(1, clock.currentTime / clock.duration)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(hasDuration ? Self.format(fraction * clock.duration) : "--:--")
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)

            HairlineSlider(
                value: fraction,
                thickness: 3, activeThickness: 6,
                isEnabled: hasDuration,
                onChange: { value in
                    isDragging = true
                    dragValue = value
                },
                onCommit: { value in
                    playerModel.seek(to: value * clock.duration)
                    isDragging = false
                }
            )
            .frame(height: 14)

            durationLabel
                .frame(width: 44, alignment: .leading)
        }
    }

    /// Total length, or "−m:ss" remaining; click to switch.
    private var durationLabel: some View {
        let remaining = clock.duration * (1 - fraction)
        return Button(action: { showRemaining.toggle() }) {
            Text(hasDuration
                 ? (showRemaining ? "\u{2212}" + Self.format(remaining) : Self.format(clock.duration))
                 : "--:--")
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasDuration)
        .help(showRemaining ? "Showing time remaining — click to show track length"
                            : "Showing track length — click to show time remaining")
    }

    private static func format(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Binding var searchText: String
    var searchFocused: FocusState<Bool>.Binding
    @Binding var selectedSource: SourceItem?
    @Binding var expandedSections: Set<String>
    let genres: [String]
    let artists: [String]
    let albums: [String]
    let playlists: [PlaylistRow]
    let upNext: [UpNextItem]
    let isShuffling: Bool
    /// For Up Next actions only (not observed; the values above drive updates).
    let player: PlayerModel
    let trackCount: Int
    @Binding var equalizerPreset: EQPreset

    var body: some View {
        VStack(spacing: 0) {
            SidebarSearchField(text: $searchText, isFocused: searchFocused)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 6)

            sections

            Divider()
            equalizerSwitch
        }
        .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
    }

    /// Flat | Bass Boost, pinned to the bottom of the sidebar.
    private var equalizerSwitch: some View {
        HStack(spacing: 8) {
            Text("EQ")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            Picker("Equalizer", selection: $equalizerPreset) {
                ForEach(EQPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .help("Equalizer: Flat, or Bass Boost (like Apple Music's Bass Booster)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var sections: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                // Library section
                SidebarSectionHeader(
                    title: "Library",
                    isExpanded: expandedSections.contains("Library"),
                    action: { toggleSection("Library") }
                )

                if expandedSections.contains("Library") {
                    SidebarItem(
                        title: "All Tracks",
                        icon: "music.note.list",
                        count: trackCount,
                        isSelected: selectedSource == .library,
                        action: { selectedSource = .library }
                    )

                    // Same symbols as Apple Music's sidebar
                    SidebarDisclosureGroup(
                        title: "Artists",
                        icon: "music.microphone",
                        items: artists,
                        selectedSource: $selectedSource,
                        sourceBuilder: { .artist($0) }
                    )

                    SidebarDisclosureGroup(
                        title: "Genres",
                        icon: "guitars",
                        items: genres,
                        selectedSource: $selectedSource,
                        sourceBuilder: { .genre($0) }
                    )

                    SidebarDisclosureGroup(
                        title: "Albums",
                        icon: "square.stack",
                        items: albums,
                        selectedSource: $selectedSource,
                        sourceBuilder: { .album($0) }
                    )
                }

                // Up Next section
                SidebarSectionHeader(
                    title: isShuffling ? "Up Next · Shuffled" : "Up Next",
                    isExpanded: expandedSections.contains("Up Next"),
                    action: { toggleSection("Up Next") },
                    accessory: upNext.isEmpty ? nil : SidebarSectionHeader.Accessory(
                        title: "Clear",
                        help: "Clear Up Next: playback stops after the current track",
                        action: { player.clearUpNext() }
                    )
                )

                if expandedSections.contains("Up Next") {
                    UpNextList(items: upNext, player: player)
                }

                // Playlists section
                SidebarSectionHeader(
                    title: "Playlists",
                    isExpanded: expandedSections.contains("Playlists"),
                    action: { toggleSection("Playlists") }
                )

                if expandedSections.contains("Playlists") {
                    PlaylistSidebarList(playlists: playlists, selectedSource: $selectedSource)
                }

            }
            .padding(.bottom, 8)
        }
    }

    private func toggleSection(_ section: String) {
        if expandedSections.contains(section) {
            expandedSections.remove(section)
        } else {
            expandedSections.insert(section)
        }
    }
}

// MARK: - Status bar (bottom of the window)

/// Full-width bar under everything: the latest status message on the left
/// ("Playing: …", sync results, errors), track count and total length centred.
struct LibraryStatusBar: View {
    let summary: LibrarySummary?
    let status: String

    /// Same height as the track table's column header.
    static let height: CGFloat = 28

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Text(text)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)

                // Left-aligned, cut off well before the centred text
                Text(status)
                    .truncationMode(.tail)
                    .frame(width: max(0, geo.size.width * 0.3), alignment: .leading)
                    .padding(.leading, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(status)
            }
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .lineLimit(1)
            .frame(height: geo.size.height)
        }
        .frame(height: Self.height)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
    }

    private var text: String {
        guard let summary else { return "" }
        let tracks = "\(summary.trackCount.formatted()) \(summary.trackCount == 1 ? "track" : "tracks")"
        return tracks + "  ·  " + Self.duration(summary.totalSeconds)
    }

    /// e.g. "92 days, 4 hours, 12 minutes"
    private static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .full
        // The app's text is English; without this the units follow the
        // system language ("101 Tage, 4 Stunden…") next to English words.
        var calendar = Calendar.current
        calendar.locale = Locale(identifier: "en_US")
        formatter.calendar = calendar
        return formatter.string(from: max(0, seconds)) ?? ""
    }
}

// MARK: - Up Next

/// Queued tracks (reorderable by drag & drop), then where the list continues.
struct UpNextList: View {
    let items: [UpNextItem]
    let player: PlayerModel

    var body: some View {
        if items.isEmpty {
            Text("Nothing queued")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .padding(.leading, 24)
                .padding(.vertical, 2)
        } else {
            // Gap between rows so the covers don't touch
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if let caption = caption(before: index) {
                        captionRow(caption, showsClear: item.isQueued)
                    }
                    row(for: item)
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// "Queued" / "Then from list" labels, only when there is a queue.
    private func caption(before index: Int) -> String? {
        guard items.contains(where: \.isQueued) else { return nil }
        let item = items[index]
        let previous = index > 0 ? items[index - 1] : nil
        guard previous?.isQueued != item.isQueued else { return nil }
        if item.isQueued { return "Queued" }
        // An upcoming row above the queue only happens under repeat-one
        return previous == nil ? "Repeating" : "Then from list"
    }

    private func captionRow(_ title: String, showsClear: Bool) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
            Spacer()
            if showsClear {
                Button("Clear") { player.clearQueue() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundColor(.accentColor)
                    .help("Remove all queued tracks")
            }
        }
        .padding(.leading, 24)
        .padding(.trailing, 10)
        .padding(.top, 2)
    }

    @ViewBuilder
    private func row(for item: UpNextItem) -> some View {
        switch item {
        case .queued(let entry):
            QueuedUpNextRow(entry: entry, player: player)
        case .upcoming(let track, _):
            UpNextRow(track: track) { player.play(track) }
                .contextMenu {
                    Button("Play Now") { player.play(track) }
                    Button("Play Next") { player.enqueueNext([track]) }
                }
        }
    }
}

/// A queued Up Next entry: drag it onto another queued entry to reorder.
struct QueuedUpNextRow: View {
    let entry: QueueEntry
    let player: PlayerModel

    /// Drag payload; the prefix keeps it from matching ordinary dragged text.
    static let payloadPrefix = "soundplayer-queue-entry:"

    @State private var isDropTarget = false

    var body: some View {
        UpNextRow(track: entry.track, isQueued: true) { player.playQueued(entry.id) }
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.accentColor, lineWidth: 1.5)
                    .opacity(isDropTarget ? 1 : 0)
                    .padding(.leading, 20)
                    .padding(.trailing, 4)
            )
            .draggable(Self.payloadPrefix + entry.id.uuidString) {
                // Drag preview: the cover and title
                HStack(spacing: 6) {
                    ArtworkThumbnail(track: entry.track, size: 24)
                    Text(entry.track.name).font(.system(size: 12)).lineLimit(1)
                }
                .padding(4)
            }
            .dropDestination(for: String.self) { payloads, _ in
                guard let payload = payloads.first, payload.hasPrefix(Self.payloadPrefix),
                      let id = UUID(uuidString: String(payload.dropFirst(Self.payloadPrefix.count))) else { return false }
                player.moveQueued(id, to: entry.id)
                return true
            } isTargeted: { isDropTarget = $0 }
            .contextMenu {
                Button("Play Now") { player.playQueued(entry.id) }
                Button("Move to Top") { player.moveQueuedToTop(entry.id) }
                Divider()
                Button("Remove from Up Next") { player.removeQueued(entry.id) }
                Button("Clear Queue") { player.clearQueue() }
            }
    }
}

/// Cover, then title over artist; double-click plays the track now.
struct UpNextRow: View {
    let track: Track
    var isQueued = false
    let onPlay: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            ArtworkThumbnail(track: track, size: 32)

            VStack(alignment: .leading, spacing: 1) {
                Text(track.name)
                    .font(.system(size: 12))
                Text(track.artist)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 24)
        .padding(.trailing, 8)
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        .cornerRadius(4)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2, perform: onPlay)
        .help(isQueued
              ? "\(track.name) — \(track.artist)\nDouble-click to play now · drag to reorder"
              : "\(track.name) — \(track.artist)\nDouble-click to play now")
    }
}

// MARK: - Sidebar search field

struct SidebarSearchField: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            TextField("Search", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused(isFocused)
                .onExitCommand { text = "" } // Esc clears
            if !text.isEmpty {
                Button(action: { text = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color(NSColor.textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(isFocused.wrappedValue ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.15), lineWidth: 1)
        )
    }
}

struct SidebarSectionHeader: View {
    let title: String
    let isExpanded: Bool
    let action: () -> Void
    /// Optional small button at the right end of the header (e.g. "Clear").
    var accessory: Accessory? = nil

    struct Accessory {
        let title: String
        let help: String
        let action: () -> Void
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(width: 12)
                    Text(title)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.secondary)
                        .textCase(.uppercase)
                    Spacer()
                }
                .padding(.leading, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let accessory {
                Button(accessory.title, action: accessory.action)
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundColor(.accentColor)
                    .help(accessory.help)
                    .padding(.leading, 6)
            }
        }
        .padding(.trailing, 10)
    }
}

struct SidebarItem: View {
    let title: String
    let icon: String
    let count: Int?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                    .frame(width: 16)
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                Text(title)
                    .lineLimit(1)
                    .foregroundColor(isSelected ? .accentColor : .primary)
                Spacer()
                if let count = count {
                    Text("\(count)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 8)
            .padding(.leading, 16)
            .padding(.vertical, 3)
            .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
            .cornerRadius(4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Music.app's playlists, with folders that expand and collapse (the
/// expanded folders are remembered across launches). Selecting a folder
/// shows every track in it, like Music.app does.
struct PlaylistSidebarList: View {
    let playlists: [PlaylistRow]
    @Binding var selectedSource: SourceItem?

    /// Expanded folder IDs, comma separated (hex).
    @AppStorage("expandedPlaylistFolders") private var expandedStorage = ""

    private var expanded: Set<UInt64> {
        Set(expandedStorage.split(separator: ",").compactMap { UInt64($0, radix: 16) })
    }

    var body: some View {
        let expanded = self.expanded
        if playlists.isEmpty {
            Text("No playlists")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.leading, 40)
                .padding(.vertical, 3)
        }
        ForEach(playlists.filter { $0.ancestors.allSatisfy(expanded.contains) }) { row in
            PlaylistSidebarRow(
                row: row,
                isExpanded: expanded.contains(row.id),
                isSelected: selectedSource == .playlist(row.id),
                toggle: { toggle(row.id) },
                select: { selectedSource = .playlist(row.id) }
            )
        }
    }

    private func toggle(_ id: UInt64) {
        var set = expanded
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
        expandedStorage = set.map { String($0, radix: 16) }.sorted().joined(separator: ",")
    }
}

struct PlaylistSidebarRow: View {
    let row: PlaylistRow
    let isExpanded: Bool
    let isSelected: Bool
    let toggle: () -> Void
    let select: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // Chevron column: folders only, but every row keeps the space so
            // icons line up
            Group {
                if row.kind == .folder {
                    Button(action: toggle) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .frame(width: 12, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isExpanded ? "Collapse folder" : "Expand folder")
                } else {
                    Color.clear.frame(width: 12, height: 16)
                }
            }

            Button(action: select) {
                HStack {
                    Image(systemName: row.icon)
                        .frame(width: 16)
                        .foregroundColor(isSelected ? .accentColor : .secondary)
                    Text(row.name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundColor(isSelected ? .accentColor : .primary)
                    Spacer(minLength: 4)
                    Text("\(row.count)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(row.name)
        }
        .padding(.horizontal, 8)
        .padding(.leading, 16 + CGFloat(row.depth) * 14)
        .padding(.vertical, 3)
        .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
        .cornerRadius(4)
    }
}

struct SidebarDisclosureGroup: View {
    let title: String
    let icon: String
    let items: [String]
    @Binding var selectedSource: SourceItem?
    let sourceBuilder: (String) -> SourceItem

    @State private var isExpanded = false
    @State private var filterText = ""

    var filteredItems: [String] {
        if filterText.isEmpty {
            return items
        }
        return items.filter { $0.lowercased().contains(filterText.lowercased()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { isExpanded.toggle() }) {
                HStack {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(width: 12)
                    Image(systemName: icon)
                        .frame(width: 16)
                        .foregroundColor(.secondary)
                    Text(title)
                        .foregroundColor(.primary)
                    Spacer()
                    Text("\(items.count)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.leading, 16)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                if items.count > 20 {
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        TextField("Filter", text: $filterText)
                            .font(.caption)
                            .textFieldStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.leading, 32)
                    .padding(.vertical, 2)
                }

                ForEach(filteredItems.prefix(100), id: \.self) { item in
                    let source = sourceBuilder(item)
                    SidebarItem(
                        title: item,
                        icon: "",
                        count: nil,
                        isSelected: selectedSource == source,
                        action: { selectedSource = source }
                    )
                    .padding(.leading, 16)
                }

                if filteredItems.count > 100 {
                    Text("... and \(filteredItems.count - 100) more")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.leading, 40)
                }
            }
        }
    }
}

// MARK: - Album Cover (bottom of left column, sidebar width)

struct AlbumCoverView: View {
    @EnvironmentObject var playerModel: PlayerModel

    private let size: CGFloat = 220

    var body: some View {
        ZStack {
            Color(NSColor.controlBackgroundColor)

            if let artwork = playerModel.albumArtwork {
                Image(nsImage: artwork)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "music.note")
                        .font(.system(size: 44))
                        .foregroundColor(.secondary.opacity(0.35))
                    if let track = playerModel.currentTrack {
                        Text(track.album)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    }
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Column Browser (Genre | Artist | Album, Rhythmbox-style)

struct ColumnBrowserView: View {
    let genres: [String]
    let artists: [String]
    let albums: [String]
    @Binding var selectedGenre: String?
    @Binding var selectedArtist: String?
    @Binding var selectedAlbum: String?
    /// Selects "All Genres / All Artists / All Albums".
    var onReset: () -> Void = {}

    /// Bumped when a column header is clicked: all three columns scroll to the top.
    @State private var scrollToTopRequest = 0

    /// Header click: back to "All …" in every column, scrolled to the top.
    private func resetToAll() {
        onReset()
        scrollToTopRequest += 1
    }

    var body: some View {
        HStack(spacing: 0) {
            BrowserColumn(
                title: "Genre", items: genres,
                selected: $selectedGenre, allLabel: "All Genres",
                scrollToTopRequest: scrollToTopRequest,
                onHeaderClick: resetToAll
            )

            Divider()

            BrowserColumn(
                title: "Artist", items: artists,
                selected: $selectedArtist, allLabel: "All Artists",
                scrollToTopRequest: scrollToTopRequest,
                onHeaderClick: resetToAll
            )

            Divider()

            BrowserColumn(
                title: "Album", items: albums,
                selected: $selectedAlbum, allLabel: "All Albums",
                scrollToTopRequest: scrollToTopRequest,
                onHeaderClick: resetToAll
            )
        }
        .frame(height: 200)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.3))
    }
}

struct BrowserColumn: View {
    let title: String
    let items: [String]
    @Binding var selected: String?
    let allLabel: String
    /// Changes when the column should scroll back to the top.
    let scrollToTopRequest: Int
    let onHeaderClick: () -> Void

    /// Scroll target for the "All …" row (can't collide with a real name).
    private static let topID = "\u{1}top"

    var body: some View {
        VStack(spacing: 0) {
            // Clicking the header jumps the browser columns back to the top
            Button(action: onHeaderClick) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
            .help("Show all, back to the top")

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        BrowserRow(title: allLabel, isSelected: selected == nil) {
                            selected = nil
                        }
                        .id(Self.topID)

                        ForEach(items, id: \.self) { item in
                            BrowserRow(title: item, isSelected: selected == item) {
                                // Clicking the selected item again clears the selection
                                selected = (selected == item) ? nil : item
                            }
                        }
                    }
                }
                .onChange(of: scrollToTopRequest) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(Self.topID, anchor: .top)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct BrowserRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Group {
                        if isSelected {
                            Color.accentColor.opacity(0.25)
                        } else if isHovered {
                            Color.primary.opacity(0.08)
                        } else {
                            Color.clear
                        }
                    }
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Track List (native Table: row recycling, column resize/reorder, sorting)

struct TrackListView: View {
    let tracks: [Track]
    @Binding var sortOrder: [KeyPathComparator<Track>]
    /// The track to mark with the speaker icon (nil when paused/stopped).
    let playingTrackID: UInt64?
    /// The loaded track (playing or paused).
    let currentTrackID: UInt64?
    /// While shuffling, the current track is kept in the middle of the list.
    let isShuffling: Bool
    /// Used for actions only. Deliberately NOT observed: observing it would
    /// re-render the table on any player change.
    let playerModel: PlayerModel

    @State private var selection: Set<Track.ID> = []
    @State private var scroller = TableScroller()
    /// Column widths, order and visibility (right-click a header); kept per window.
    @SceneStorage("trackTableColumns") private var columnCustomization = TableColumnCustomization<Track>()

    var body: some View {
        // Sorting is done by LibraryBrowserModel (fast precomputed keys);
        // the table only reports which column/direction was clicked.
        Table(tracks, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columnCustomization) {
            TableColumn("") { track in
                if track.persistentID == playingTrackID {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundColor(.accentColor)
                        .font(.caption2)
                }
            }
            .width(16)
            .customizationID("playing")

            TableColumn("Track", value: \.name)
                .width(min: 80, ideal: 280)
                .customizationID("track")

            TableColumn("Artist", value: \.artist)
                .width(min: 60, ideal: 180)
                .customizationID("artist")

            TableColumn("Album", value: \.album)
                .width(min: 60, ideal: 200)
                .customizationID("album")

            TableColumn("Genre", value: \.genre)
                .width(min: 40, ideal: 120)
                .customizationID("genre")

            TableColumn("Time", value: \.durationMs) { track in
                Text(Formatters.duration(milliseconds: track.durationMs))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 40, ideal: 50)
            .customizationID("time")

            TableColumn("Plays", value: \.playCount) { track in
                // Blank rather than "0" for tracks never played
                Text(track.playCount > 0 ? "\(track.playCount)" : "")
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 40, ideal: 50)
            .customizationID("plays")

            TableColumn("Last Played", value: \.lastPlayedSortDate) { track in
                Text(Formatters.lastPlayed(track.lastPlayedDate))
                    .monospacedDigit() // digits line up down the column
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 130)
            .customizationID("lastPlayed")

            TableColumn("Rating", value: \.rating) { track in
                RatingView(track: track) { rating in
                    playerModel.setRating(for: track, rating: rating)
                }
            }
            .width(min: 80, ideal: 90)
            .customizationID("rating")
        }
        .alternatingRowBackgrounds()
        // Double-click (or Return) plays; right-click offers Play / Play Next
        .contextMenu(forSelectionType: Track.ID.self) { ids in
            Button("Play") { play(ids) }
                .disabled(ids.isEmpty)
            Button(ids.count > 1 ? "Play Next (\(ids.count) Tracks)" : "Play Next") { queueNext(ids) }
                .disabled(ids.isEmpty)
        } primaryAction: { ids in
            play(ids)
        }
        .background(TableViewLocator(scroller: scroller))
        // Shuffle: bring each new track to the centre of the list, so the
        // eye can stay in one place while tracks jump around
        .onChange(of: currentTrackID) { _, id in
            if isShuffling { centreOnTrack(id) }
        }
        .onChange(of: isShuffling) { _, shuffling in
            if shuffling { centreOnTrack(currentTrackID) }
        }
    }

    private func centreOnTrack(_ id: UInt64?) {
        guard let id, let row = tracks.firstIndex(where: { $0.persistentID == id }) else { return }
        scroller.centre(row: row)
    }

    /// Play the first of the given tracks in display order.
    private func play(_ ids: Set<Track.ID>) {
        guard let track = tracks.first(where: { ids.contains($0.id) }) else { return }
        playerModel.play(track)
    }

    /// Queue the given tracks to play next, in display order.
    private func queueNext(_ ids: Set<Track.ID>) {
        playerModel.enqueueNext(tracks.filter { ids.contains($0.id) })
    }
}

// MARK: - Formatters (shared: creating a DateFormatter per row is expensive)

enum Formatters {
    private static let lastPlayedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    /// Blank when the track has never been played.
    static func lastPlayed(_ date: Date?) -> String {
        date.map { lastPlayedFormatter.string(from: $0) } ?? ""
    }

    static func duration(milliseconds ms: UInt32) -> String {
        let totalSeconds = Int(ms) / 1000
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

// MARK: - Rating View (click or drag; drag left past the first star to clear)

struct RatingView: View {
    let track: Track
    /// Called with the new rating (0-100 in steps of 20).
    let onRate: (UInt8) -> Void

    @State private var dragStars: Int? = nil
    @State private var hoveredStar: Int? = nil

    private let starWidth: CGFloat = 14

    private var displayStars: Int {
        dragStars ?? hoveredStar ?? track.starCount
    }

    /// True in a selected table row, whose highlight is the accent colour.
    @Environment(\.backgroundProminence) private var backgroundProminence

    /// The system highlight colour (System Settings → Appearance), or white
    /// on a selected row so the stars don't vanish into the highlight.
    /// Read from AppKit directly: it always follows the system setting
    /// (including live changes), whereas SwiftUI's generic accentColor can
    /// fall back to blue.
    private var filledStarColor: Color {
        backgroundProminence == .increased ? .white : Color(nsColor: .controlAccentColor)
    }

    private var emptyStarColor: Color {
        backgroundProminence == .increased ? .white.opacity(0.4) : .secondary.opacity(0.3)
    }

    var body: some View {
        HStack(spacing: 2) {
            // Love heart (read-only for now — not exposed via AppleScript)
            if track.isLoved {
                Image(systemName: "heart.fill")
                    .font(.caption2)
                    .foregroundColor(.red)
            }

            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { star in
                    Image(systemName: star <= displayStars ? "star.fill" : "star")
                        .font(.caption2)
                        .foregroundColor(star <= displayStars ? filledStarColor : emptyStarColor)
                        .frame(width: starWidth, height: 16)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            hoveredStar = hovering ? star : nil
                        }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        dragStars = stars(at: value.location.x)
                    }
                    .onEnded { value in
                        let stars = stars(at: value.location.x)
                        let wasTap = abs(value.translation.width) < 3
                        dragStars = nil
                        if wasTap && stars == track.starCount {
                            // Clicking the current rating again clears it
                            onRate(0)
                        } else {
                            onRate(UInt8(stars * 20))
                        }
                    }
            )
        }
    }

    /// Map an x position within the star row to a star count (0...5).
    /// Dragging left of the first star yields 0, which clears the rating.
    private func stars(at x: CGFloat) -> Int {
        guard x >= 0 else { return 0 }
        return min(Int(x / starWidth) + 1, 5)
    }
}


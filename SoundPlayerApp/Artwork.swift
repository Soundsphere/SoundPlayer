import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import MusicDbParser

/// Small cover thumbnails for lists (e.g. Up Next), read from the files'
/// embedded artwork off the main thread and cached per track.
@MainActor
final class ArtworkThumbnailCache {
    static let shared = ArtworkThumbnailCache()

    /// Thumbnails are decoded at this size (pixels, longest side): enough for
    /// a 32 pt image on a Retina display, far smaller than full-size covers.
    static let maxPixelSize = 96
    private static let capacity = 300

    private var images: [UInt64: NSImage] = [:]
    /// Tracks known to have no embedded artwork (don't look again).
    private var missing: Set<UInt64> = []
    /// Loads in progress, so a track's file is only read once at a time.
    private var inFlight: [UInt64: Task<NSImage?, Never>] = [:]

    func thumbnail(for track: Track) async -> NSImage? {
        let id = track.persistentID
        if let image = images[id] { return image }
        if missing.contains(id) { return nil }
        if let task = inFlight[id] { return await task.value }
        guard let url = track.fileURL else { return nil }

        let task = Task<NSImage?, Never> {
            let cgImage = await Task.detached(priority: .utility) {
                await Self.loadThumbnail(from: url, maxPixelSize: Self.maxPixelSize)
            }.value
            return cgImage.map { NSImage(cgImage: $0, size: .zero) }
        }
        inFlight[id] = task
        let image = await task.value
        inFlight[id] = nil

        if images.count + missing.count >= Self.capacity {
            images.removeAll()
            missing.removeAll()
        }
        if let image { images[id] = image } else { missing.insert(id) }
        return image
    }

    /// First embedded artwork image, decoded straight to thumbnail size.
    nonisolated static func loadThumbnail(from url: URL, maxPixelSize: Int) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else { return nil }
        for item in metadata where item.commonKey == .commonKeyArtwork {
            guard let data = try? await item.load(.dataValue),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { continue }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return image
            }
        }
        return nil
    }
}

/// A square cover thumbnail; shows a placeholder while loading or when the
/// file has no artwork, so rows keep the same layout either way.
struct ArtworkThumbnail: View {
    let track: Track
    var size: CGFloat = 32

    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color.secondary.opacity(0.15)
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.4))
                    .foregroundColor(.secondary.opacity(0.6))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: track.persistentID) {
            image = nil
            image = await ArtworkThumbnailCache.shared.thumbnail(for: track)
        }
    }
}

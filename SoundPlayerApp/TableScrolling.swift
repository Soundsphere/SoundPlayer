import AppKit
import SwiftUI

/// Precise scrolling for the SwiftUI track `Table`.
///
/// SwiftUI's `ScrollViewReader.scrollTo` only reaches rows near the visible
/// area of a `Table` (tested: a row ~15,000 rows away didn't move at all), so
/// this talks to the `NSTableView` underneath instead.
@MainActor
final class TableScroller {
    fileprivate weak var tableView: NSTableView?
    fileprivate weak var locator: NSView?

    /// Scroll so `row` sits in the vertical centre of the visible rows
    /// (below the column header). Near the start/end of the list it stops
    /// at the edge.
    func centre(row: Int, animated: Bool = true) {
        if tableView == nil { locate() }
        guard let table = tableView, let scroll = table.enclosingScrollView,
              row >= 0, row < table.numberOfRows else { return }
        let clip = scroll.contentView
        let rowRect = table.rect(ofRow: row)
        let insetTop = scroll.contentInsets.top
        let visibleHeight = clip.bounds.height - insetTop
        let maxY = max(-insetTop, table.frame.height - clip.bounds.height)
        let y = min(max(rowRect.midY - insetTop - visibleHeight / 2, -insetTop), maxY)
        let origin = NSPoint(x: clip.bounds.origin.x, y: y)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                clip.animator().setBoundsOrigin(origin)
            }
        } else {
            clip.setBoundsOrigin(origin)
        }
        scroll.reflectScrolledClipView(clip)
    }

    /// Find the nearest NSTableView around the locator view.
    fileprivate func locate() {
        var ancestor = locator?.superview
        while let view = ancestor {
            if let table = Self.findTable(in: view) {
                tableView = table
                return
            }
            ancestor = view.superview
        }
    }

    private static func findTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for subview in view.subviews {
            if let table = findTable(in: subview) { return table }
        }
        return nil
    }
}

/// Invisible view placed behind the `Table`; connects the scroller to the
/// `NSTableView` once it is in a window.
struct TableViewLocator: NSViewRepresentable {
    let scroller: TableScroller

    func makeNSView(context: Context) -> NSView {
        let view = LocatorView()
        view.scroller = scroller
        scroller.locator = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class LocatorView: NSView {
        weak var scroller: TableScroller?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // The table is assembled in the same pass; look once layout is done.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.scroller?.locate() }
            }
        }
    }
}

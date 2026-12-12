// The Dock icon shows running transfers: a thick green bar across the bottom of the icon, gone when nothing runs.
import AppKit

final class DockProgressView: NSView {
    var icon: NSImage?
    var fraction: Double = 0

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        (icon ?? NSApp.applicationIconImage)?.draw(in: b)
        // The icon's body sits 10 % inside the tile.
        let body = b.insetBy(dx: b.width * 0.1, dy: b.height * 0.1)
        let track = NSRect(x: body.minX + body.width * 0.08, y: body.minY + body.height * 0.07,
                           width: body.width * 0.84, height: body.height * 0.15)
        let line = max(b.width * 0.006, 0.5)
        let back = NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2)
        NSColor(white: 0.03, alpha: 1).setFill(); back.fill()
        NSColor.white.withAlphaComponent(0.35).setStroke(); back.lineWidth = line; back.stroke()
        let inner = track.insetBy(dx: line * 2.5, dy: line * 2.5)
        // Never narrower than a dot, so a job that has just started is already visible.
        let w = max(inner.width * CGFloat(min(max(fraction, 0), 1)), inner.height)
        NSColor(srgbRed: 126 / 255, green: 211 / 255, blue: 154 / 255, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: inner.minX, y: inner.minY, width: w, height: inner.height),
                     xRadius: inner.height / 2, yRadius: inner.height / 2).fill()
    }
}

enum DockProgress {
    private static var shown: Int?
    private static var jobs: Double?
    /// Unloading a camera card runs in its own window, outside the job queue.
    static var card: Double? { didSet { redraw() } }

    /// nil = nothing runs: the plain icon comes back.
    static func show(_ fraction: Double?) { jobs = fraction; redraw() }

    /// Redraws only when the whole percent changes.
    private static func redraw() {
        let fraction = jobs ?? card
        let percent = fraction.map { Int(min(max($0, 0), 1) * 100) }
        guard percent != shown, let tile = NSApp?.dockTile else { return }
        shown = percent
        if let fraction {
            let v = tile.contentView as? DockProgressView ?? DockProgressView(frame: NSRect(origin: .zero, size: tile.size))
            v.fraction = fraction
            tile.contentView = v
        } else {
            tile.contentView = nil
        }
        tile.display()
    }
}

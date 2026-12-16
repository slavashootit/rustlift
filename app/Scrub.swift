// Thumbnail that scrubs through a video's frames as the mouse moves across it.
import AppKit
import AVFoundation
import QuickLookThumbnailing

/// Posters and frame strips shared by every pane.
final class Thumbs {
    static let shared = Thumbs()
    private let posters = NSCache<NSString, NSImage>()
    private var strips: [String: [CGImage?]] = [:]
    private var stripOrder: [String] = []
    private var generators: [String: AVAssetImageGenerator] = [:]
    static let frames = 16

    func poster(_ path: String, size: CGSize, scale: CGFloat, done: @escaping (NSImage) -> Void) -> NSImage? {
        if let p = posters.object(forKey: path as NSString) { return p }
        // A thumbnail reads the file itself: on a server that is a download per file, and it can stall the whole connection.
        if Servers.isRemote(path) { return nil }
        let req = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: size, scale: scale, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { [weak self] rep, _ in
            guard let img = rep?.nsImage else { return }
            DispatchQueue.main.async {
                self?.posters.setObject(img, forKey: path as NSString)
                done(img)
            }
        }
        return nil
    }

    /// Frames for scrubbing; `update` fires on the main thread as each frame arrives.
    func strip(_ path: String, duration: Double, update: @escaping () -> Void) -> [CGImage?] {
        if let s = strips[path] { return s }
        if Servers.isRemote(path) { return Array(repeating: nil, count: Self.frames) }
        strips[path] = Array(repeating: nil, count: Self.frames)
        stripOrder.append(path)
        if stripOrder.count > 60, let old = stripOrder.first { // keep memory bounded
            stripOrder.removeFirst(); strips[old] = nil; generators[old]?.cancelAllCGImageGeneration(); generators[old] = nil
        }
        guard duration > 0 else { return strips[path]! }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 480, height: 480)
        let tol = CMTime(seconds: duration / Double(Self.frames) / 2, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        generators[path] = gen
        let times = (0..<Self.frames).map { i in
            NSValue(time: CMTime(seconds: duration * (Double(i) + 0.5) / Double(Self.frames), preferredTimescale: 600))
        }
        gen.generateCGImagesAsynchronously(forTimes: times) { [weak self] requested, image, _, _, _ in
            let idx = times.firstIndex { $0.timeValue == requested } ?? 0
            DispatchQueue.main.async {
                guard let self, self.strips[path] != nil, let image else { return }
                self.strips[path]![idx] = image
                update()
            }
        }
        return strips[path]!
    }
}

final class ScrubThumb: NSView {
    var path = "" { didSet { if path != oldValue { scrubX = nil; loadPoster() } } }
    var duration: Double = 0
    var isVideo = false
    var fallback: NSImage?
    private var poster: NSImage?
    private var scrubX: CGFloat? { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 3
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    private func loadPoster() {
        poster = nil
        let p = path
        guard !p.isEmpty else { needsDisplay = true; return }
        poster = Thumbs.shared.poster(p, size: CGSize(width: 320, height: 200), scale: window?.backingScaleFactor ?? 2) { [weak self] img in
            guard let self, self.path == p else { return }
            self.poster = img
            self.needsDisplay = true
        }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { scrub(e) }
    override func mouseMoved(with e: NSEvent) { scrub(e) }
    override func mouseExited(with e: NSEvent) { scrubX = nil }

    private func scrub(_ e: NSEvent) {
        guard isVideo, duration > 0 else { return }
        scrubX = min(max(convert(e.locationInWindow, from: nil).x, 0), bounds.width)
    }

    override func draw(_ r: NSRect) {
        T.track.setFill(); bounds.fill()
        var image: NSImage? = poster ?? fallback
        var aspectFit = poster == nil
        if let x = scrubX, bounds.width > 0 {
            let strip = Thumbs.shared.strip(path, duration: duration) { [weak self] in self?.needsDisplay = true }
            let i = min(Int(x / bounds.width * CGFloat(Thumbs.frames)), Thumbs.frames - 1)
            if let cg = strip[i] ?? strip.compactMap({ $0 }).first {
                image = NSImage(cgImage: cg, size: .zero)
                aspectFit = false
            }
        }
        if let image {
            let s = image.size
            var dst = bounds
            if s.width > 0, s.height > 0 {
                let k = aspectFit ? min(bounds.width / s.width, bounds.height / s.height) : max(bounds.width / s.width, bounds.height / s.height)
                let w = s.width * k, h = s.height * k
                dst = NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
                if aspectFit { dst = dst.insetBy(dx: dst.width * 0.15, dy: dst.height * 0.15) }
            }
            image.draw(in: dst)
        }
        if let x = scrubX {
            T.accent.setFill()
            NSRect(x: x - 1, y: 0, width: 2, height: bounds.height).fill()
            let t = Media.duration(max(duration * Double(x / max(bounds.width, 1)), 0.001))
            let a: [NSAttributedString.Key: Any] = [.font: T.digits(10.5, .medium), .foregroundColor: NSColor.white]
            let str = NSAttributedString(string: t.isEmpty ? "0:00" : t, attributes: a)
            let sz = str.size()
            let pill = NSRect(x: bounds.maxX - sz.width - 8, y: 3, width: sz.width + 6, height: sz.height + 1)
            NSColor(white: 0, alpha: 0.65).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 2, yRadius: 2).fill()
            str.draw(at: NSPoint(x: pill.minX + 3, y: pill.minY))
        }
    }
}

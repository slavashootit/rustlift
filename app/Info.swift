// ⌘I «Інформація»: what is in the selection — sizes, counts, types, video duration, dates.
import AppKit

struct InfoStats {
    var files = 0, folders = 0, links = 0, denied = 0
    var bytes: UInt64 = 0, disk: UInt64 = 0
    /// Відео, Аудіо, Фото, Інше → count and bytes.
    var kinds: [String: (n: Int, bytes: UInt64)] = [:]
    var oldest: Date?, newest: Date?
    var biggest: (name: String, bytes: UInt64)?
    var av: [String] = []
}

final class InfoCancel { var on = false }

enum InfoScan {
    static let kindOrder = ["Відео", "Аудіо", "Фото", "Інше"]
    /// Blocking. The chosen folders themselves are not counted, only what is inside them.
    /// macOS litter (.DS_Store, ._ twins on exFAT) is left out of every number.
    static func run(_ urls: [URL], cancel: InfoCancel, progress: (InfoStats) -> Void) -> InfoStats {
        var s = InfoStats(), shown = Date()
        func add(_ u: URL, top: Bool) {
            let name = u.lastPathComponent
            if !top, name == ".DS_Store" || name.hasPrefix("._") { return }
            // lstat, not URL resource values: those took 100 s on 25 000 files of an exFAT disk.
            var st = stat()
            guard lstat(u.path, &st) == 0 else { s.denied += 1; return }
            if st.st_mode & S_IFMT == S_IFLNK { s.links += 1; return }
            if st.st_mode & S_IFMT == S_IFDIR { if !top { s.folders += 1 }; return }
            let size = UInt64(max(st.st_size, 0))
            s.files += 1; s.bytes += size; s.disk += UInt64(max(st.st_blocks, 0)) * 512
            let ext = u.pathExtension.lowercased()
            let kind = Media.video.contains(ext) ? "Відео" : Media.audio.contains(ext) ? "Аудіо" : Media.image.contains(ext) ? "Фото" : "Інше"
            s.kinds[kind, default: (0, 0)].n += 1; s.kinds[kind]!.bytes += size
            if kind == "Відео" || kind == "Аудіо" { s.av.append(u.path) }
            if size > (s.biggest?.bytes ?? 0) { s.biggest = (name, size) }
            do {
                let d = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                s.oldest = min(s.oldest ?? d, d); s.newest = max(s.newest ?? d, d)
            }
        }
        for root in urls where !cancel.on {
            add(root, top: true)
            var st = stat()
            guard lstat(root.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { continue }
            let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in s.denied += 1; return true })
            while !cancel.on, let u = walk?.nextObject() as? URL {
                autoreleasepool { add(u, top: false) }
                if Date().timeIntervalSince(shown) > 0.15 { shown = Date(); progress(s) }
            }
        }
        return s
    }

    static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let d = n % 10, h = n % 100
        return "\(T.num(n)) \(d == 1 && h != 11 ? one : (2...4).contains(d) && !(12...14).contains(h) ? few : many)"
    }
    static func filesText(_ n: Int) -> String { plural(n, "файл", "файли", "файлів") }
    static func foldersText(_ n: Int) -> String { plural(n, "тека", "теки", "тек") }
}

final class InfoPanel: NSPanel {
    override func cancelOperation(_ sender: Any?) { close() }
}

final class InfoController: NSObject, NSWindowDelegate {
    static let shared = InfoController()
    private static let width: CGFloat = 400

    private(set) var panel: InfoPanel?
    private(set) var done = false
    private(set) var sized = false
    private var cancel = InfoCancel()
    private var urls: [URL] = []
    private var stats = InfoStats()
    private var duration = 0.0, probed = 0
    private var single: MediaInfo?
    private let stack = NSStackView()

    static func show(_ urls: [URL], over window: NSWindow?) {
        guard !urls.isEmpty else { NSSound.beep(); return }
        shared.open(urls, over: window)
    }

    private func open(_ urls: [URL], over window: NSWindow?) {
        cancel.on = true
        cancel = InfoCancel()
        self.urls = urls; stats = InfoStats(); duration = 0; probed = 0; single = nil; done = false; sized = false
        let p = panel ?? makePanel()
        panel = p
        p.title = urls.count == 1 ? "Інформація" : "Інформація — \(urls.count) обрано"
        render()
        if !p.isVisible {
            if let w = window { p.setFrameTopLeftPoint(NSPoint(x: w.frame.midX - Self.width / 2, y: w.frame.maxY - 120)) } else { p.center() }
        }
        p.makeKeyAndOrderFront(nil)
        scan(cancel)
    }

    private func makePanel() -> InfoPanel {
        let p = InfoPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.delegate = self
        p.backgroundColor = T.panel
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor), stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        p.contentView = root
        return p
    }

    func windowWillClose(_ notification: Notification) { cancel.on = true }

    private func scan(_ token: InfoCancel) {
        let urls = self.urls
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func post(_ change: @escaping (InfoController) -> Void) {
                DispatchQueue.main.async { guard let self, !token.on else { return }; change(self); self.render() }
            }
            let s = InfoScan.run(urls, cancel: token) { part in post { $0.stats = part } }
            post { $0.stats = s; $0.sized = true }
            // Durations come after the sizes: ffprobe is slow on a first visit (cached afterwards).
            var total = 0.0, i = 0
            // On a server every probe is a download: a folder there gets sizes only, a single file is still read below.
            let av = urls.contains { Servers.isRemote($0.path) } ? [] : s.av
            while i < av.count, !token.on {
                let chunk = Array(av[i..<min(i + 24, av.count)])
                total += ((try? Core.probe(chunk)) ?? []).reduce(0) { $0 + $1.duration }
                i += chunk.count
                let (t, n) = (total, i)
                post { $0.duration = t; $0.probed = n }
            }
            var one: MediaInfo?
            if urls.count == 1, !urls[0].hasDirectoryPath, Media.image.union(Media.video).union(Media.audio).contains(urls[0].pathExtension.lowercased()) {
                one = (try? Core.probe([urls[0].path]))?.first
            }
            post { $0.single = one; $0.done = true }
        }
    }

    // MARK: view

    private func text(_ s: String, _ font: NSFont, _ color: NSColor, width: CGFloat) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = font; l.textColor = color; l.isSelectable = true
        l.preferredMaxLayoutWidth = width
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: width).isActive = true
        return l
    }

    private func row(_ key: String, _ value: String) {
        let k = text(key, T.ui(11.5), T.muted, width: 96)
        let v = text(value, T.digits(11.5), T.fg, width: Self.width - 36 - 96 - 10)
        let r = NSStackView(views: [k, v])
        r.orientation = .horizontal; r.alignment = .firstBaseline; r.spacing = 10
        stack.addArrangedSubview(r)
    }

    private func gap() {
        let line = NSBox(); line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: Self.width - 36).isActive = true
        stack.addArrangedSubview(line)
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let s = stats, first = urls[0]
        let values = try? first.resourceValues(forKeys: [.isDirectoryKey, .localizedTypeDescriptionKey, .creationDateKey, .contentModificationDateKey, .volumeNameKey, .volumeAvailableCapacityKey])
        let dirs = urls.filter(\.hasDirectoryPath).count
        let title = urls.count == 1 ? first.lastPathComponent
            : "Обрано: " + [dirs > 0 ? InfoScan.foldersText(dirs) : "", urls.count - dirs > 0 ? InfoScan.filesText(urls.count - dirs) : ""].filter { !$0.isEmpty }.joined(separator: ", ")
        stack.addArrangedSubview(text(title, T.ui(15, .semibold), T.fg, width: Self.width - 36))
        stack.addArrangedSubview(text(T.size(s.bytes) + (sized ? "" : "  рахую…"), T.digits(24, .medium), T.accent, width: Self.width - 36))
        gap()
        let folder = urls.count > 1 || values?.isDirectory == true
        if urls.count == 1, let kind = values?.localizedTypeDescription { row("Тип", kind) }
        if folder {
            row("Усередині", InfoScan.filesText(s.files) + (s.folders > 0 ? ", " + InfoScan.foldersText(s.folders) : ""))
        }
        row("Точно", "\(s.bytes.formatted(.number.locale(Locale(identifier: "uk_UA")))) байтів")
        row("На диску", T.size(s.disk))
        if folder {
            for k in InfoScan.kindOrder where s.files > 0 {
                guard let v = s.kinds[k] else { continue }
                row(k, "\(InfoScan.filesText(v.n)) · \(T.size(v.bytes))")
            }
        }
        if sized, !s.av.isEmpty {
            let t = Media.duration(duration)
            if probed < s.av.count { row("Тривалість", (t.isEmpty ? "" : t + " · ") + "рахую \(probed) з \(s.av.count)") }
            else if !t.isEmpty { row("Тривалість", t) }
        }
        if let m = single, m.error == nil {
            let frame = [Media.frame(m), m.kind == "video" ? Media.fps(m) + " к/с" : "", Media.codec(m)].filter { !$0.isEmpty }.joined(separator: " · ")
            if !frame.isEmpty { row("Кадр", frame) }
            let more = Media.details(m)
            if !more.isEmpty { row("Деталі", more) }
        }
        if folder, s.files > 1, let b = s.biggest { row("Найбільший", "\(b.name) · \(T.size(b.bytes))") }
        gap()
        if folder, let a = s.oldest, let b = s.newest, s.files > 1 {
            row("Файли за", "\(T.dateFmt.string(from: a)) — \(T.dateFmt.string(from: b))")
        }
        if urls.count == 1 {
            if let d = values?.creationDate { row("Створено", T.dateFmt.string(from: d)) }
            if let d = values?.contentModificationDate { row("Змінено", T.dateFmt.string(from: d)) }
        }
        row("Де", first.deletingLastPathComponent().path)
        if let n = values?.volumeName {
            var free = ""
            if let a = try? FileManager.default.attributesOfFileSystem(forPath: first.path), let f = a[.systemFreeSize] as? UInt64 { free = " · вільно \(T.size(f))" }
            row("Диск", n + free)
        }
        if s.denied > 0 { row("Увага", "Немає доступу: \(s.denied) — вони не пораховані") }
        fit()
    }

    /// The window follows its content, the top edge stays where it is.
    private func fit() {
        guard let p = panel else { return }
        stack.layoutSubtreeIfNeeded()
        let top = p.frame.maxY
        p.setContentSize(NSSize(width: Self.width, height: stack.fittingSize.height))
        p.setFrameTopLeftPoint(NSPoint(x: p.frame.minX, y: top))
    }
}

/// `--snapshot-info out.png path…`: the panel for these paths drawn into a PNG, no clicks.
func infoSnapshot(to out: String, paths: [String]) {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    var dir: ObjCBool = false
    let started = Date()
    InfoController.show(paths.map { _ = FileManager.default.fileExists(atPath: $0, isDirectory: &dir); return URL(fileURLWithPath: $0, isDirectory: dir.boolValue) }, over: nil)
    let limit = Date().addingTimeInterval(Double(ProcessInfo.processInfo.environment["RUSTLIFT_INFO_WAIT"] ?? "") ?? 60)
    var sizedAt: TimeInterval?
    while !InfoController.shared.done, Date() < limit {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        if sizedAt == nil, InfoController.shared.sized { sizedAt = Date().timeIntervalSince(started) }
    }
    print(String(format: "розмір за %.1f с, усе за %.1f с, готово: %@", sizedAt ?? -1, Date().timeIntervalSince(started), InfoController.shared.done ? "так" : "ні"))
    guard let v = InfoController.shared.panel?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
    v.cacheDisplay(in: v.bounds, to: rep)
    let img = NSImage(size: v.bounds.size, flipped: false) { r in
        T.panel.setFill(); r.fill()
        return rep.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
    }
    if let t = img.tiffRepresentation, let b = NSBitmapImageRep(data: t) { try? b.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out)) }
}

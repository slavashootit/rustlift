// «Що змінилось» (T13): files changed today / yesterday / this week on every plugged-in disk — from the catalogs
// plus what FSEvents reported since launch (the Mac's catalog refreshes only every 6 hours).
import AppKit
import CoreServices

struct ChFile: Decodable { let name: String; let path: String; let size: UInt64; let mtime: Int64 }
struct ChGroup: Decodable { let volume: String; let folder: String; let count: Int; let bytes: UInt64; let latest: Int64; let files: [ChFile] }
struct Changes: Decodable { let from: Int64; let to: Int64; let total: Int; let disks: Int; let groups: [ChGroup]; let millis: Double }

extension Core {
    static func navChanged(_ range: String, volumes: [Volume], live: [String]) -> Changes? {
        try? callPublic(rl_nav_changed(range, navJSON(volumes), navJSON(live)), Changes.self)
    }
}

/// Paths of files created / changed / renamed since launch, from FSEvents (home folder and /Volumes).
final class LiveChanges {
    private var stream: FSEventStreamRef?
    private let lock = NSLock()
    private var paths: [String: Int] = [:]   // path → order
    private var order = 0
    static let cap = 20_000
    /// T28: every path that changed (files, folders, removals), for the live layer of the search index.
    var onBatch: (([String]) -> Void)?

    func start(_ roots: [String]) {
        guard stream == nil else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, n, rawPaths, flags, _ in
            guard let info else { return }
            let me = Unmanaged<LiveChanges>.fromOpaque(info).takeUnretainedValue()
            let arr = unsafeBitCast(rawPaths, to: NSArray.self)
            var got: [String] = []
            var every: [String] = []
            for i in 0..<n {
                let f = Int(flags[i])
                if f & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved) != 0,
                   f & kFSEventStreamEventFlagItemIsSymlink == 0,
                   let p = arr[i] as? String, !LiveChanges.obviousNoise(p) {
                    every.append(p)
                }
                guard f & kFSEventStreamEventFlagItemIsFile != 0,
                      f & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemRenamed) != 0,
                      let p = arr[i] as? String, !LiveChanges.obviousNoise(p) else { continue }
                got.append(p)
            }
            if !got.isEmpty { me.note(got) }
            if !every.isEmpty { me.onBatch?(every) }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        guard let s = FSEventStreamCreate(nil, cb, &ctx, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags) else { return }
        FSEventStreamSetDispatchQueue(s, DispatchQueue(label: "rustlift.fsevents", qos: .utility))
        FSEventStreamStart(s)
        stream = s
    }

    /// Cheap pre-filter (the core filters properly): hidden parts and Library never get stored.
    static func obviousNoise(_ p: String) -> Bool {
        p.contains("/.") || p.contains("/Library/") || p.contains("/node_modules/") || p.contains("/target/")
    }

    private func note(_ ps: [String]) {
        lock.lock(); defer { lock.unlock() }
        for p in ps { order += 1; paths[p] = order }
        if paths.count > Self.cap {
            let keep = paths.sorted { $0.value > $1.value }.prefix(Self.cap * 3 / 4)
            paths = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    var all: [String] { lock.lock(); defer { lock.unlock() }; return Array(paths.keys) }

    var running: Bool { stream != nil }

    /// Switched off (T15): no more FSEvents, and what was seen is forgotten.
    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
        lock.lock(); paths = [:]; lock.unlock()
    }
}

final class ChangesController {
    weak var app: AppDelegate?
    let live = LiveChanges()
    private(set) var todayCount: Int?
    private var timer: Timer?
    private var window: ChangesWindow?
    var onChange: (() -> Void)?
    private let queue = DispatchQueue(label: "rustlift.changes", qos: .utility)

    func stop() {
        live.stop()
        timer?.invalidate(); timer = nil
        todayCount = nil
        window?.close()
        onChange?()
    }

    func dropWindow() { window?.close(); window = nil }

    func start() {
        guard Prefs.on(.changes), timer == nil || !live.running else { return }
        live.start([FileManager.default.homeDirectoryForCurrentUser.path, "/Volumes"])
        recount()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.recount() }
    }

    func recount() {
        guard Prefs.on(.changes) else { return }
        let vols = app?.sidebar.volumes ?? []
        let live = live.all
        queue.async { [weak self] in
            let n = Core.navChanged("today", volumes: vols, live: live)?.total
            DispatchQueue.main.async {
                guard let self, n != self.todayCount else { return }
                self.todayCount = n
                self.onChange?()
            }
        }
    }

    func show(_ range: String) {
        guard let app else { return }
        if window == nil { window = ChangesWindow(app: app, controller: self) }
        window?.show(range)
    }

    func load(_ range: String, done: @escaping (Changes?) -> Void) {
        let vols = app?.sidebar.volumes ?? []
        let live = live.all
        queue.async {
            let c = Core.navChanged(range, volumes: vols, live: live)
            DispatchQueue.main.async { done(c) }
        }
    }
}

/// The window: Сьогодні / Вчора / Цього тижня, groups by disk and folder, newest first.
final class ChangesWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private enum Row { case group(ChGroup), file(ChFile), more(ChGroup) }
    private weak var app: AppDelegate?
    private weak var ctl: ChangesController?
    private var rows: [Row] = []
    private var range = "today"
    private let ranges = [("today", "Сьогодні"), ("yesterday", "Вчора"), ("week", "Цього тижня")]
    private let seg = NSSegmentedControl()
    private let summary = label("", T.ui(13, .medium), T.fg)
    private let detail = label("", T.ui(11.5), T.muted)
    private let table = NSTableView()

    convenience init(app: AppDelegate?, controller: ChangesController) {
        let w = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 680),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "Що змінилось"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 620, height: 420)
        self.init(window: w)
        self.app = app
        ctl = controller
        build()
        w.center()
    }

    private func build() {
        let root = Fill(T.bg)
        window!.contentView = root
        let top = Fill(T.chrome)
        let title = label("Що змінилось", T.ui(15, .semibold), T.fg)
        seg.segmentCount = ranges.count
        for (i, r) in ranges.enumerated() { seg.setLabel(r.1, forSegment: i); seg.setWidth(0, forSegment: i) }
        seg.trackingMode = .selectOne
        calmSegments(seg)
        seg.controlSize = .small
        seg.target = self
        seg.action = #selector(rangeChanged)
        seg.translatesAutoresizingMaskIntoConstraints = false
        seg.setAccessibilityLabel("Період")
        let line = Fill(T.line)
        [title, seg, summary, detail].forEach(top.addSubview)
        let col = NSTableColumn(identifier: .init("c")); col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil; table.backgroundColor = T.bg; table.intercellSpacing = .zero
        table.style = .plain
        table.allowsMultipleSelection = true
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(openRow)
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: true)
        let scroll = NSScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.autohidesScrollers = true
        let hint = label("Подвійний клік — показати в панелі. Файли можна тягнути в панель, у Finder чи на полицю (⌘⇧B).", T.ui(11.5), T.off)
        [top, line, scroll, hint].forEach(root.addSubview)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor), top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor), top.heightAnchor.constraint(equalToConstant: 92),
            title.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 84), title.topAnchor.constraint(equalTo: top.topAnchor, constant: 12),
            seg.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 18), seg.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            summary.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 20), summary.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 16),
            detail.leadingAnchor.constraint(equalTo: summary.trailingAnchor, constant: 10), detail.firstBaselineAnchor.constraint(equalTo: summary.firstBaselineAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: top.trailingAnchor, constant: -20),
            line.topAnchor.constraint(equalTo: top.bottomAnchor), line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: line.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8), scroll.bottomAnchor.constraint(equalTo: hint.topAnchor, constant: -8),
            hint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), hint.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
        ])
    }

    func show(_ r: String) {
        range = r
        seg.selectedSegment = ranges.firstIndex { $0.0 == r } ?? 0
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        reload()
    }

    @objc private func rangeChanged() {
        range = ranges[max(seg.selectedSegment, 0)].0
        reload()
    }

    private func reload() {
        summary.stringValue = "Рахую…"
        detail.stringValue = ""
        let r = range
        ctl?.load(r) { [weak self] c in
            guard let self, self.range == r else { return }
            self.fill(c)
        }
    }

    func fill(_ c: Changes?) {
        guard let c else { summary.stringValue = "Не вдалося порахувати"; rows = []; table.reloadData(); return }
        let when = ranges.first { $0.0 == range }?.1.lowercased() ?? ""
        if c.total == 0 {
            summary.stringValue = "\(when.prefix(1).uppercased() + when.dropFirst()) нічого не змінилось"
        } else {
            summary.stringValue = "\(when.prefix(1).uppercased() + when.dropFirst()): \(filesWord(UInt64(c.total))) у \(T.num(c.groups.count)) \(c.groups.count == 1 ? "теці" : "теках")"
        }
        detail.stringValue = c.disks > 0 ? "на \(c.disks) \(c.disks == 1 ? "диску" : "дисках") · без службового (.DS_Store, кеші, Library, target, node_modules)" : ""
        rows = []
        for g in c.groups {
            rows.append(.group(g))
            g.files.forEach { rows.append(.file($0)) }
            if g.count > g.files.count { rows.append(.more(g)) }
        }
        table.reloadData()
    }

    private func url(_ r: Row) -> URL {
        switch r {
        case .group(let g), .more(let g): return URL(fileURLWithPath: g.folder)
        case .file(let f): return URL(fileURLWithPath: f.path)
        }
    }

    @objc private func openRow() {
        let i = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard rows.indices.contains(i), let app else { return }
        let u = url(rows[i])
        guard FileManager.default.fileExists(atPath: u.path) else { NSSound.beep(); return }
        switch rows[i] {
        case .file: app.reveal(u)
        default: app.active.go(u); app.window.makeKeyAndOrderFront(nil)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .group = rows[row] { return 34 }
        return 26
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HitRow() }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let u = url(rows[row])
        return FileManager.default.fileExists(atPath: u.path) ? u as NSURL : nil
    }

    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let v = NSView()
        switch rows[row] {
        case .group(let g):
            let ic = symbol("folder", 12, T.accent)
            let t = label(Nav.tilde(g.folder), T.ui(13, .semibold), T.fg)
            t.lineBreakMode = .byTruncatingHead
            let d = label(g.volume, T.ui(11.5), T.muted)
            let n = label("\(g.count)", T.digits(11.5, .semibold), T.accent)
            t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            [ic, t, d, n].forEach(v.addSubview)
            NSLayoutConstraint.activate([
                ic.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 10), ic.centerYAnchor.constraint(equalTo: v.centerYAnchor, constant: 3),
                t.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), t.centerYAnchor.constraint(equalTo: ic.centerYAnchor),
                t.trailingAnchor.constraint(lessThanOrEqualTo: d.leadingAnchor, constant: -10),
                d.trailingAnchor.constraint(equalTo: n.leadingAnchor, constant: -12), d.centerYAnchor.constraint(equalTo: ic.centerYAnchor),
                n.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -14), n.centerYAnchor.constraint(equalTo: ic.centerYAnchor),
            ])
            v.setAccessibilityLabel("Тека \(g.folder), \(g.volume), змін: \(g.count)")
        case .file(let f):
            let ic = NSImageView(image: NSWorkspace.shared.icon(forFile: f.path))
            ic.translatesAutoresizingMaskIntoConstraints = false
            let t = label(f.name, T.ui(13), T.fg)
            let time = label(T.when(Int64(f.mtime)), T.digits(10.5), T.muted)
            let s = label(T.size(f.size), T.digits(10.5), T.muted)
            s.alignment = .right
            t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            [ic, t, time, s].forEach(v.addSubview)
            NSLayoutConstraint.activate([
                ic.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 32), ic.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                ic.widthAnchor.constraint(equalToConstant: 16), ic.heightAnchor.constraint(equalToConstant: 16),
                t.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), t.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                t.trailingAnchor.constraint(lessThanOrEqualTo: time.leadingAnchor, constant: -12),
                time.trailingAnchor.constraint(equalTo: s.leadingAnchor, constant: -14), time.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                s.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -14), s.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                s.widthAnchor.constraint(equalToConstant: 70),
            ])
            v.toolTip = f.path
        case .more(let g):
            let t = label("…і ще \(g.count - g.files.count) — подвійний клік відкриє теку", T.ui(11.5), T.muted)
            v.addSubview(t)
            NSLayoutConstraint.activate([
                t.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 56), t.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            ])
        }
        return v
    }
}

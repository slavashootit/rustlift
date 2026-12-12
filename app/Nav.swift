// Navigation (T13): folder history and the ⌘P jump window; palette actions for navigation, changes and the shelf.
import AppKit

struct JumpHit: Decodable {
    let path: String
    let name: String
    let volume: String
    let state: String       // here | drawer
    let source: String      // history | catalog
    let visits: UInt32
    let last: Int64
    let score: Double
}
struct JumpResult: Decodable { let hits: [JumpHit]; let forgotten: Int; let millis: Double }

extension Core {
    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Rustlift")
    static let historyFile = support.appendingPathComponent("history.json").path

    @discardableResult static func navOpen(_ file: String) -> Int { (try? callPublic(rl_nav_open(file), Int.self)) ?? 0 }
    static func navVisit(_ path: String) { _ = try? callPublic(rl_nav_visit(path), Int.self) }
    static func navJump(_ q: String, limit: Int = 40, volumes: [Volume]) -> JumpResult? {
        try? callPublic(rl_nav_jump(q, UInt32(limit), navJSON(volumes)), JumpResult.self)
    }
}

enum Nav {
    private static let visits = DispatchQueue(label: "rustlift.history", qos: .utility)
    /// Off the main thread: history writes never slow a folder change.
    static func visit(_ url: URL) {
        let p = url.standardizedFileURL.path
        visits.async { Core.navVisit(p) }
    }

    private static var app: AppDelegate? { NSApp.delegate as? AppDelegate }

    /// Everything T13 adds, for the ⌘K palette (T17).
    static func actions(app: AppDelegate) -> [Archive.Action] {
        // Switched-off features (T15) leave their actions out.
        let all: [Archive.Action] = [
            Archive.Action(id: "nav.jump", title: "Перейти до теки…", key: "⌘P") { [weak app] in app?.showJump() },
            Archive.Action(id: "nav.back", title: "Назад", key: "⌘[") { [weak app] in app?.active.back() },
            Archive.Action(id: "nav.forward", title: "Вперед", key: "⌘]") { [weak app] in app?.active.forward() },
            Archive.Action(id: "changes.today", title: "Що змінилось сьогодні", key: "") { [weak app] in app?.showChanges("today") },
            Archive.Action(id: "changes.yesterday", title: "Що змінилось вчора", key: "") { [weak app] in app?.showChanges("yesterday") },
            Archive.Action(id: "changes.week", title: "Що змінилось цього тижня", key: "") { [weak app] in app?.showChanges("week") },
            Archive.Action(id: "shelf.toggle", title: "Кошик збирання", key: "⌘⇧B") { [weak app] in app?.toggleShelf() },
            Archive.Action(id: "shelf.add", title: "Покласти на полицю", key: "⌘B") { [weak app] in app?.shelveSelection() },
            Archive.Action(id: "shelf.copy", title: "Скопіювати все з полиці сюди", key: "") { [weak app] in app?.shelf.transfer(.copy) },
            Archive.Action(id: "shelf.move", title: "Перенести все з полиці сюди", key: "") { [weak app] in app?.shelf.transfer(.move) },
            Archive.Action(id: "shelf.zip", title: "Стиснути полицю в zip", key: "") { [weak app] in app?.shelf.zip() },
            Archive.Action(id: "shelf.clear", title: "Очистити полицю", key: "") { [weak app] in app?.shelf.clear() },
        ]
        return all.filter { a in
            (Prefs.on(.shelf) || !a.id.hasPrefix("shelf.")) && (Prefs.on(.changes) || !a.id.hasPrefix("changes."))
        }
    }

    static func tilde(_ p: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }
}

/// ⌘P: a floating box over the panes — a field and the folders that fit, history first.
final class JumpController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let panel = Fill(T.panel)
    let field = NSTextField()
    private let table = NSTableView()
    private let foot = label("", T.ui(11.5), T.off)
    private var hits: [JumpHit] = []
    private var monitor: Any?
    var volumes: () -> [Volume] = { [] }
    /// Open: (folder, in a new tab?).
    var open: ((URL, Bool) -> Void)?
    var say: ((String) -> Void)?

    override init() {
        super.init()
        build()
    }

    private func build() {
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 10
        panel.layer?.borderWidth = 1
        panel.layer?.borderColor = T.border.cgColor
        panel.shadow = { let s = NSShadow(); s.shadowBlurRadius = 30; s.shadowColor = NSColor(white: 0, alpha: 0.7); s.shadowOffset = NSSize(width: 0, height: -10); return s }()
        panel.isHidden = true
        let icon = symbol("arrow.turn.down.right", 13, T.accent)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = T.ui(15)
        field.textColor = T.fg
        field.placeholderAttributedString = NSAttributedString(string: "Куди перейти? Назва теки, шматок шляху…", attributes: [.foregroundColor: T.muted, .font: T.ui(15)])
        field.delegate = self
        field.setAccessibilityLabel("Перейти до теки")
        let line = Fill(T.line)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 42
        table.intercellSpacing = .zero
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(clicked)
        table.addTableColumn(NSTableColumn(identifier: .init("j")))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        scroll.documentView = table
        foot.stringValue = "↵ відкрити тут    ⌘↵ у новій вкладці    ↑↓ вибрати    Esc закрити"
        [icon, field, line, scroll, foot].forEach(panel.addSubview)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16), icon.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            field.topAnchor.constraint(equalTo: panel.topAnchor, constant: 14), field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            field.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16),
            line.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 12), line.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: panel.trailingAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 4), scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6), scroll.bottomAnchor.constraint(equalTo: foot.topAnchor, constant: -6),
            foot.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16), foot.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -10),
        ])
    }

    var isShown: Bool { !panel.isHidden }

    func show() {
        let wasHidden = panel.isHidden
        panel.isHidden = false
        if wasHidden { Motion.reveal(panel, anchor: CGPoint(x: 0.5, y: 1)) }   // T29
        field.stringValue = ""
        panel.window?.makeFirstResponder(field)
        refresh()
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
                guard let self, self.isShown, e.window === self.panel.window else { return e }
                if !self.panel.convert(self.panel.bounds, to: nil).contains(e.locationInWindow) { self.hide() }
                return e
            }
        }
    }

    func hide() {
        if !panel.isHidden { Motion.ghostOut(panel, anchor: CGPoint(x: 0.5, y: 1)) }   // T29: closes faster than it opens
        panel.isHidden = true
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
    }

    func refresh() {
        hits = Core.navJump(field.stringValue, volumes: volumes())?.hits ?? []
        table.reloadData()
        if !hits.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false); table.scrollRowToVisible(0) }
    }

    func controlTextDidChange(_ n: Notification) { refresh() }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            pick(newTab: NSEvent.modifierFlags.contains(.command)); return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        default: return false
        }
    }

    private func move(_ d: Int) {
        guard !hits.isEmpty else { return }
        let r = min(max(table.selectedRow + d, 0), hits.count - 1)
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    @objc private func clicked() { pick(newTab: NSEvent.modifierFlags.contains(.command)) }

    /// Opens the chosen folder; one on an unplugged disk only explains.
    func pick(newTab: Bool, row: Int? = nil) {
        let r = row ?? table.selectedRow
        guard hits.indices.contains(r) else { NSSound.beep(); return }
        let h = hits[r]
        if h.state != "here" {
            say?("«\(h.name)» на диску \(h.volume.isEmpty ? "якого нема" : h.volume), а він у шухляді — підключи його, і тека відкриється")
            NSSound.beep()
            return
        }
        hide()
        open?(URL(fileURLWithPath: h.path), newTab)
    }

    /// For selftest: what the box would list for a query.
    func results(for q: String) -> [JumpHit] { field.stringValue = q; refresh(); return hits }

    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HitRow() }
    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let v = (tableView.makeView(withIdentifier: .init("jump"), owner: self) as? JumpCell) ?? JumpCell()
        v.identifier = .init("jump")
        v.set(hits[row])
        return v
    }
}

final class JumpCell: NSView {
    private let icon = symbol("folder", 14, T.fg2)
    private let name = label("", T.ui(13, .medium), T.fg)
    private let path = label("", T.ui(11.5), T.muted)
    private let right = label("", T.digits(10.5), T.off)
    private let drawer = label(" у шухляді ", T.ui(10.5, .medium), T.onAccent)

    init() {
        super.init(frame: .zero)
        drawer.wantsLayer = true; drawer.drawsBackground = true; drawer.backgroundColor = T.accent; drawer.layer?.cornerRadius = 3
        right.alignment = .right
        path.lineBreakMode = .byTruncatingHead
        [icon, name, path, right, drawer].forEach(addSubview)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), name.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            name.trailingAnchor.constraint(lessThanOrEqualTo: drawer.leadingAnchor, constant: -8),
            path.leadingAnchor.constraint(equalTo: name.leadingAnchor), path.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            path.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -10),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), right.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            drawer.trailingAnchor.constraint(equalTo: right.leadingAnchor, constant: -8), drawer.centerYAnchor.constraint(equalTo: name.centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ h: JumpHit) {
        name.stringValue = h.name
        path.stringValue = Nav.tilde((h.path as NSString).deletingLastPathComponent)
        let here = h.state == "here"
        name.textColor = here ? T.fg : T.muted
        icon.contentTintColor = here ? (h.source == "history" ? T.fg2 : T.muted) : T.off
        drawer.isHidden = here
        let src = h.source == "history" ? "\(h.visits)×" : "каталог"
        right.stringValue = h.volume.isEmpty ? src : "\(h.volume) · \(src)"
        toolTip = "\(h.path)\n" + (h.source == "history" ? "Ти відкривав цю теку \(h.visits) раз(ів)" : "Знайдено в каталозі диска")
        setAccessibilityLabel("\(h.name), \(here ? "" : "у шухляді, ")\(h.volume)")
    }
}

/// `--selftest` (T13): history and ⌘P, «Що змінилось», the shelf — all in the selftest's throwaway folder.
func navSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let root = base.appendingPathComponent("T13")
    let a = root.appendingPathComponent("Проєкти/Альфатех_зима")
    let b = root.appendingPathComponent("Архів/Альфатех_старе")
    for d in [a, b] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
    // 1. History through the bridge, a «restart», ⌘P ranking, layout, the drawer.
    let hist = root.appendingPathComponent("history.json").path
    Core.navOpen(hist)
    Core.navVisit(a.path); Core.navVisit(a.path); Core.navVisit(b.path)
    Core.navVisit("/Volumes/НемаДискаT13/Монтаж")
    let known = Core.navOpen(hist)
    let r = Core.navJump("альфатех", volumes: [])?.hits ?? []
    let jc = JumpController()
    let viaBox = jc.results(for: "fkmaf") // «альфа» typed in the English layout
    let drawer = Core.navJump("монтаж", volumes: [])?.hits.first
    check("навігація: історія й ⌘P через міст", known == 3 && r.map(\.path) == [a.path, b.path] && r.first?.visits == 2
          && viaBox.first?.path == a.path && drawer?.state == "drawer",
          "після перезапуску \(known) теки, ⌘P «альфатех» → \(r.map(\.name)), «fkmaf» → \(viaBox.first?.name ?? "—"), відключений → \(drawer?.state ?? "—")")
    // 2. «Що змінилось сьогодні»: a scanned test disk, service files left out, a live change added.
    let disk = root.appendingPathComponent("ДискЗмін")
    for (rel, data) in [("Звіти/звіт.pdf", "x"), ("Звіти/.DS_Store", "x"), ("Library/x.plist", "x"), ("code/target/app", "x"), ("Фото/кадр.jpg", "x")] {
        let u = disk.appendingPathComponent(rel)
        try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: u.path, contents: Data(data.utf8))
    }
    Core.indexScan(uuid: "SELFTEST-T13", name: "ТЕСТ-T13", roots: [disk.path])
    let until = Date().addingTimeInterval(10)
    while Core.indexStatus().contains(where: { $0.scanning }) || !Core.indexStatus().contains(where: { $0.uuid == "SELFTEST-T13" }), Date() < until { usleep(20_000) }
    let liveFile = disk.appendingPathComponent("Нове/щойно.txt")
    try? fm.createDirectory(at: liveFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    fm.createFile(atPath: liveFile.path, contents: Data("x".utf8))
    let ch = Core.navChanged("today", volumes: [], live: [liveFile.path])
    let mine = (ch?.groups ?? []).filter { $0.folder.hasPrefix(disk.path) }
    let names = Set(mine.flatMap { $0.files.map(\.name) })
    check("навігація: що змінилось сьогодні", names == ["звіт.pdf", "кадр.jpg", "щойно.txt"] && mine.allSatisfy { $0.count == $0.files.count },
          "\(names.sorted()) у \(mine.count) теках; усього сьогодні \(ch?.total ?? -1)")
    // 3. The shelf: references only, an unplugged disk, survives a restart, the copy job, the search drag format.
    let src = root.appendingPathComponent("Полиця")
    try? fm.createDirectory(at: src, withIntermediateDirectories: true)
    let f1 = src.appendingPathComponent("кадр.jpg"), f2 = src.appendingPathComponent("звіт.pdf")
    fm.createFile(atPath: f1.path, contents: Data(repeating: 7, count: 1000))
    fm.createFile(atPath: f2.path, contents: Data(repeating: 8, count: 2000))
    let shelfFile = root.appendingPathComponent("shelf.json").path
    let sc = ShelfController()
    sc.open(shelfFile)
    let pb = NSPasteboard(name: NSPasteboard.Name("rustlift-selftest-\(getpid())"))
    pb.clearContents()
    let item = NSPasteboardItem()
    let hit = ShelfAdd(path: "/Volumes/НемаДискаT13/кліп.mov", uuid: "NOPE-T13", volume: "НемаДискаT13", size: 5_000_000, is_dir: false)
    item.setString(String(decoding: (try? JSONEncoder().encode(hit)) ?? Data(), as: UTF8.self), forType: .rustliftHit)
    let fileItem = NSPasteboardItem()
    fileItem.setString(f1.absoluteString, forType: .fileURL)
    pb.writeObjects([item, fileItem])
    let dropped = ShelfView.adds(from: pb)
    pb.releaseGlobally()
    sc.add(dropped + [ShelfAdd(path: f2.path), ShelfAdd(path: f1.path)])
    let again = ShelfController()
    again.open(shelfFile)
    let st = again.state
    let dest = root.appendingPathComponent("Збірка")
    try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
    var copied = false
    let here = st.rows.filter { $0.state == "here" }.map(\.path)
    if let id = try? Core.startJob(.copy, here, to: dest.path) {
        var s = try? Core.status(id)
        let deadline = Date().addingTimeInterval(20)
        while s?.finished != true, Date() < deadline { usleep(20_000); s = try? Core.status(id) }
        copied = s?.state == "done" && fm.fileExists(atPath: dest.appendingPathComponent("кадр.jpg").path) && fm.fileExists(atPath: dest.appendingPathComponent("звіт.pdf").path)
    }
    let untouched = fm.fileExists(atPath: f1.path) && fm.fileExists(atPath: f2.path)
    check("навігація: полиця переживає перезапуск і копіює сюди", st.rows.count == 3 && st.here == 2 && st.drawer == 1 && copied && untouched
          && st.rows.first { $0.state == "drawer" }?.volume == "НемаДискаT13",
          "після перезапуску \(st.rows.count) (на місці \(st.here), у шухляді \(st.drawer)), копія \(copied ? "є" : "нема"), оригінали \(untouched ? "на місці" : "зникли")")
}

/// `--snapshot-nav prefix`: ⌘P, the shelf and «Що змінилось» drawn into PNGs from throwaway data (no clicks,
/// the real history and shelf are not touched). Writes prefix-jump.png, prefix-shelf.png, prefix-changes.png.
func navSnapshot(prefix: String) {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("rustlift-navsnap-\(getpid())")
    defer { try? fm.removeItem(at: base) }
    let home = base.appendingPathComponent("Робота")
    let dirs = ["Альфатех/Реклама навантажувачів", "Альфатех/Звіти 2026", "Демо 512/Чернетки", "Зйомка 2026-12-04", "Кошториси"]
    for d in dirs { try? fm.createDirectory(at: home.appendingPathComponent(d), withIntermediateDirectories: true) }
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    Core.navOpen(base.appendingPathComponent("history.json").path)
    for (d, n) in [(dirs[0], 6), (dirs[1], 3), (dirs[2], 2), (dirs[3], 1), (dirs[4], 1)] { for _ in 0..<n { Core.navVisit(home.appendingPathComponent(d).path) } }
    Core.navVisit("/Volumes/KINGSTON-демо/PROJECTS/Альфатех/!RENDER")
    func png(_ v: NSView, _ out: String) {
        v.layoutSubtreeIfNeeded(); v.displayIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    }
    func host(_ v: NSView, _ size: NSSize) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        let root = Fill(T.bg)
        w.contentView = root
        root.addSubview(v)
        NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: root.topAnchor), v.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                                     v.leadingAnchor.constraint(equalTo: root.leadingAnchor), v.trailingAnchor.constraint(equalTo: root.trailingAnchor)])
        return w
    }
    let jc = JumpController()
    let w1 = host(jc.panel, NSSize(width: 660, height: 440))
    jc.panel.isHidden = false
    _ = jc.results(for: "альфа")
    png(w1.contentView!, prefix + "-jump.png")
    // Shelf: two files here and one on an unplugged disk.
    let f1 = home.appendingPathComponent("Кошториси/кошторис грудень.xlsx"), f2 = home.appendingPathComponent("Альфатех/Звіти 2026/звіт листопад.pdf")
    fm.createFile(atPath: f1.path, contents: Data(repeating: 1, count: 48_000))
    fm.createFile(atPath: f2.path, contents: Data(repeating: 2, count: 1_200_000))
    let sc = ShelfController()
    sc.open(base.appendingPathComponent("shelf.json").path)
    sc.add([ShelfAdd(path: f1.path), ShelfAdd(path: f2.path),
            ShelfAdd(path: "/Volumes/KINGSTON-демо/PROJECTS/Альфатех/!RENDER/ролик_v3.mp4", uuid: "DEMO", volume: "KINGSTON", size: 840_000_000, is_dir: false)])
    let w2 = host(sc.view, NSSize(width: 240, height: 560))
    png(w2.contentView!, prefix + "-shelf.png")
    // «Що змінилось» with made-up groups (no disk is read).
    let t = Int64(Date().timeIntervalSince1970)
    let g1 = ChGroup(volume: "Macintosh HD", folder: home.appendingPathComponent("Альфатех/Звіти 2026").path, count: 3, bytes: 3_400_000, latest: t - 300,
                     files: [ChFile(name: "звіт листопад.pdf", path: f2.path, size: 1_200_000, mtime: t - 300),
                             ChFile(name: "таблиця лідів.xlsx", path: "/x/a.xlsx", size: 2_100_000, mtime: t - 2400),
                             ChFile(name: "нотатки.txt", path: "/x/n.txt", size: 4_000, mtime: t - 5000)])
    let g2 = ChGroup(volume: "KINGSTON", folder: "/Volumes/KINGSTON/PROJECTS/Демо 512/Чернетки", count: 57, bytes: 9_000_000_000, latest: t - 3600,
                     files: (1...3).map { ChFile(name: "кадр_\($0).jpg", path: "/x/\($0).jpg", size: 6_000_000, mtime: t - 3600 - Int64($0) * 60) })
    let cw = ChangesWindow(app: nil, controller: ChangesController())
    cw.window?.setFrame(NSRect(x: 0, y: 0, width: 880, height: 560), display: false)
    cw.fill(Changes(from: 0, to: 0, total: 60, disks: 2, groups: [g1, g2], millis: 4))
    png(cw.window!.contentView!, prefix + "-changes.png")
}

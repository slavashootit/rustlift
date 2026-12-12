// «Кошик збирання» (T13): a narrow third panel of references. Drop files from the panes, search, Finder or
// «Що змінилось»; nothing moves until «Скопіювати / Перенести все сюди» (ordinary core jobs; unplugged → T9 queue).
import AppKit

struct ShelfItem: Decodable {
    let path: String
    let name: String
    let parent: String
    let size: UInt64
    let is_dir: Bool
    let vol: String
    let volume: String
    let added: Int64
    let state: String    // here | drawer | gone
}
struct ShelfState: Decodable { let rows: [ShelfItem]; let here: Int; let drawer: Int; let gone: Int; let bytes: UInt64 }
/// A dropped thing: a path, or a search hit with its disk (the disk may be unplugged).
struct ShelfAdd: Codable { var path: String; var uuid = ""; var volume = ""; var size: UInt64 = 0; var is_dir = false }

extension Core {
    static let shelfFile = support.appendingPathComponent("shelf.json").path
    static func navJSON<T: Encodable>(_ v: T) -> String { String(data: (try? JSONEncoder().encode(v)) ?? Data("[]".utf8), encoding: .utf8)! }
    static func shelfOpen(_ file: String, volumes: [Volume]) -> ShelfState? { try? callPublic(rl_shelf_open(file, navJSON(volumes)), ShelfState.self) }
    static func shelfAdd(_ adds: [ShelfAdd], volumes: [Volume]) -> ShelfState? { try? callPublic(rl_shelf_add(navJSON(adds), navJSON(volumes)), ShelfState.self) }
    static func shelfRemove(_ paths: [String], volumes: [Volume]) -> ShelfState? { try? callPublic(rl_shelf_remove(navJSON(paths), navJSON(volumes)), ShelfState.self) }
    static func shelfClear(volumes: [Volume]) -> ShelfState? { try? callPublic(rl_shelf_clear(navJSON(volumes)), ShelfState.self) }
    static func shelfState(volumes: [Volume]) -> ShelfState? { try? callPublic(rl_shelf_state(navJSON(volumes)), ShelfState.self) }
    static func shelfMoved(_ pairs: [[String]], drop: Bool, volumes: [Volume]) -> ShelfState? {
        try? callPublic(rl_shelf_moved(navJSON(pairs), drop, navJSON(volumes)), ShelfState.self)
    }
}

extension NSPasteboard.PasteboardType {
    /// Search hits carry their disk, so files on unplugged disks can go onto the shelf.
    static let rustliftHit = NSPasteboard.PasteboardType("ua.slava.rustlift.hit")
}

final class ShelfController {
    weak var app: AppDelegate?
    var view = ShelfView()
    private(set) var state = ShelfState(rows: [], here: 0, drawer: 0, gone: 0, bytes: 0)
    /// The shelf's own «move here» jobs: their references go when they finish.
    var moveJobs: Set<UInt64> = []
    var volumes: () -> [Volume] = { [] }

    init() {
        view.ctl = self
    }

    func open(_ file: String = Core.shelfFile) {
        if let s = Core.shelfOpen(file, volumes: volumes()) { set(s) }
    }

    func refresh() { if let s = Core.shelfState(volumes: volumes()) { set(s) } }

    private func set(_ s: ShelfState) {
        state = s
        view.reload()
    }

    @discardableResult
    func add(_ adds: [ShelfAdd]) -> Int {
        guard !adds.isEmpty, let s = Core.shelfAdd(adds, volumes: volumes()) else { return 0 }
        let n = s.rows.count - state.rows.count
        set(s)
        if let app {
            if !app.shelfShown { app.toggleShelf() }
            app.noteStatus(n > 0 ? "На полиці +\(n) — всього \(s.rows.count). Файли лишились на місці" : "Це вже на полиці")
        }
        return n
    }

    @discardableResult func add(urls: [URL]) -> Int { add(urls.map { ShelfAdd(path: $0.path) }) }

    func remove(_ paths: [String]) { if let s = Core.shelfRemove(paths, volumes: volumes()) { set(s) } }

    func clear() {
        guard !state.rows.isEmpty, let s = Core.shelfClear(volumes: volumes()) else { return }
        set(s)
        app?.noteStatus("Полицю очищено — самі файли на місці")
    }

    /// Called when any move job finishes: shelf references follow the files (or go, for the shelf's own move).
    func moved(_ job: UInt64, _ pairs: [[String]]) {
        let drop = moveJobs.remove(job) != nil
        guard !pairs.isEmpty, state.rows.contains(where: { r in pairs.contains { $0.first == r.path } }) || drop else { return }
        if let s = Core.shelfMoved(pairs, drop: drop, volumes: volumes()) { set(s) }
    }

    /// «Скопіювати / Перенести все сюди» — into the active pane's folder.
    func transfer(_ kind: Core.Kind) {
        guard let app else { return }
        let rows = state.rows.filter { $0.state != "gone" }
        guard !rows.isEmpty else { app.noteStatus(state.rows.isEmpty ? "Полиця порожня — тягни сюди файли" : "Файлів з полиці нема на місці"); NSSound.beep(); return }
        if app.active.archive != nil { app.showError(Archive.readOnly); return }
        let dest = app.active.tab.url
        let r = app.startTransfer(rows.map { URL(fileURLWithPath: $0.path) }, to: dest, kind: kind)
        if kind == .move {
            if let id = r.job { moveJobs.insert(id) }
            // Queued for an unplugged disk: the T9 queue owns them now.
            if !r.queued.isEmpty { remove(r.queued.map(\.path)) }
        }
    }

    func zip() {
        guard let app else { return }
        let here = state.rows.filter { $0.state == "here" }.map { URL(fileURLWithPath: $0.path) }
        guard !here.isEmpty else { app.noteStatus("На полиці нема файлів на місці — стискати нічого"); NSSound.beep(); return }
        Archive.compress(here, format: "zip", window: app.window)
        let away = state.rows.count - here.count
        if away > 0 { app.noteStatus("Стискаю \(here.count); ще \(away) на відключеному диску чи зникли — пропущено") }
    }

    func reveal(_ r: ShelfItem) {
        guard let app else { return }
        if r.state == "here" { app.reveal(URL(fileURLWithPath: r.path)); return }
        app.noteStatus(r.state == "drawer" ? "«\(r.name)» на диску \(r.volume), а він у шухляді — підключи його" : "«\(r.name)» більше нема на місці")
        NSSound.beep()
    }

    /// The usual file menu (send, convert, zip, Trash…) plus the shelf's own lines, for the chosen shelf rows.
    func menu(for picked: [ShelfItem]) -> NSMenu {
        let m = NSMenu()
        guard let first = picked.first else { return m }
        let urls = picked.filter { $0.state == "here" }.map { URL(fileURLWithPath: $0.path) }
        func add(_ t: String, _ id: String, key: String = "", _ run: @escaping () -> Void) {
            let i = keyedItem(t, key, action: run)
            CtxIcons.apply(i, id: id)
            i.isEnabled = !urls.isEmpty || id == "shelfRemove"
            m.addItem(i)
        }
        add("Відкрити", "open") { urls.forEach { NSWorkspace.shared.open($0) } }
        add("Показати в панелі", "finder") { [weak self] in self?.reveal(first) }
        add("Показати у Finder", "finder") { DefaultViewer.revealInFinder(urls) }
        add("Копіювати", "copyOther", key: "⌘C") { [weak self] in self?.view.copyFiles() }
        add("Копіювати шлях", "copyPath") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(picked.map(\.path).joined(separator: "\n"), forType: .string)
        }
        if let send = Send.menuItem(for: urls, window: app?.window) { CtxIcons.apply(send, id: "send"); m.addItem(send) }
        m.addItem(.separator())
        if Prefs.on(.convert), let c = Convert.menuItem(for: urls, window: { [weak self] in self?.app?.window }, start: { [weak self] u, o in self?.app?.convert(u, o) }) {
            CtxIcons.apply(c, id: "convert"); m.addItem(c)
        }
        if Prefs.on(.archives) { add("Стиснути в zip", "archive.zip") { [weak self] in Archive.compress(urls, format: "zip", window: self?.app?.window) } }
        m.addItem(.separator())
        add("Прибрати з полиці", "shelfRemove", key: "⌫") { [weak self] in self?.remove(picked.map(\.path)) }
        add("Перемістити в Смітник", "trash", key: "⌘⌫") { [weak self] in
            guard let self, let app = self.app else { return }
            let n = app.trash(urls)
            if n > 0 { self.remove(urls.map(\.path)) }
        }
        return m
    }
}

final class ShelfView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    weak var ctl: ShelfController?
    private let table = ShelfTable()
    /// T22: in the strip on top the shelf is tiles that fill the visible space first (rows of chips), not a scrolled list.
    private let grid = ShelfGrid()
    private var isTop: Bool { Prefs.s.ui.shelf == "top" }
    /// The strip asks the window for as much height as its tiles need (up to a limit).
    var onWantsHeight: ((CGFloat) -> Void)?
    private var lastWidth: CGFloat = 0
    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        // A wider or narrower window fits more or fewer tiles in a row: ask for the height again.
        if isTop, abs(s.width - lastWidth) > 20 { lastWidth = s.width; onWantsHeight?(ShelfGrid.height(for: rows.count, width: s.width)) }
    }
    private let count = label("", T.digits(10.5), T.muted)
    private let empty = NSTextField(wrappingLabelWithString: "Тягни сюди файли з панелей, пошуку чи Finder — і з відключених дисків теж.\n\nТут лише посилання: нічого не рухається, поки не натиснеш дію внизу.")
    private var dropping = false { didSet { needsDisplay = true } }
    private var buttons: [NSButton] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        registerForDraggedTypes([.fileURL, .rustliftHit])
        let top = Prefs.s.ui.shelf == "top"
        let head = ShelfHead(T.chrome)
        head.toolTip = "Потягни заголовок угору — полиця стане смугою над панелями; праворуч — знову збоку"
        head.onDrop = { [weak self] p in self?.ctl?.app?.shelfHeadDropped(at: p) }
        let headLine = Fill(T.line)
        let left = Fill(T.line)
        let place = Hit()
        place.hoverColor = T.hover; place.radius = 4
        place.toolTip = top ? "Полицю — праворуч" : "Полицю — смугою зверху"
        place.onClick = { Prefs.update("shelf") { $0.ui.shelf = top ? "right" : "top" } }
        let placeIcon = symbol(top ? "sidebar.right" : "rectangle.topthird.inset.filled", 11, T.muted)
        place.addSubview(placeIcon)
        let title = label("Кошик збирання", T.ui(11.5, .semibold), T.fg)
        let close = Hit()
        close.hoverColor = T.hover; close.radius = 4; close.toolTip = "Сховати полицю (⌘⇧B)"
        close.onClick = { [weak self] in self?.ctl?.app?.toggleShelf() }
        let x = symbol("xmark", 10, T.muted)
        close.addSubview(x)
        table.shelf = self
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 40
        table.intercellSpacing = .zero
        table.style = .plain
        table.allowsMultipleSelection = true
        table.addTableColumn(NSTableColumn(identifier: .init("s")))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(open)
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: true)
        table.setAccessibilityLabel("Файли на полиці")
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = table
        if top {
            grid.shelf = self
            let fl = NSCollectionViewFlowLayout()
            fl.itemSize = NSSize(width: ShelfGrid.tile.width, height: ShelfGrid.tile.height)
            fl.minimumInteritemSpacing = ShelfGrid.gap; fl.minimumLineSpacing = ShelfGrid.gap
            fl.sectionInset = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
            grid.collectionViewLayout = fl
            grid.backgroundColors = [.clear]
            grid.isSelectable = true
            grid.allowsMultipleSelection = true
            grid.dataSource = grid.source
            grid.delegate = grid.source
            grid.register(ShelfTile.self, forItemWithIdentifier: ShelfTile.id)
            grid.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
            grid.setAccessibilityLabel("Файли на полиці")
            scroll.documentView = grid
        }
        empty.font = T.ui(11.5); empty.textColor = T.muted; empty.alignment = .center
        empty.translatesAutoresizingMaskIntoConstraints = false
        let acts: [(String, String, Selector)] = [
            ("Скопіювати все сюди", "У теку активної панелі, зі звіркою. Полиця лишається", #selector(copyHere)),
            ("Перенести все сюди", "У теку активної панелі, зі звіркою. Перенесене зникає з полиці; з відключених дисків — у чергу «Чекають диск»", #selector(moveHere)),
            ("Стиснути в zip", "Архів з усього, що на місці, — поруч з першим файлом", #selector(zip)),
            ("Очистити полицю", "Прибрати всі посилання; самі файли лишаються на місці", #selector(clear)),
        ]
        let stack = NSStackView()
        stack.orientation = top ? .horizontal : .vertical
        stack.alignment = top ? .centerY : .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (i, (t, tip, a)) in acts.enumerated() {
            let b = NSButton(title: t, target: self, action: a)
            b.bezelStyle = .rounded; b.controlSize = .small; b.toolTip = tip
            b.translatesAutoresizingMaskIntoConstraints = false
            if i == 0 { b.keyEquivalent = "" }
            stack.addArrangedSubview(b)
            if !top { b.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
            buttons.append(b)
        }
        let footLine = Fill(T.lineSoft)
        [head, headLine, left, title, count, place, close, scroll, empty, footLine, stack].forEach(addSubview)
        NSLayoutConstraint.activate([
            place.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -4), place.centerYAnchor.constraint(equalTo: head.centerYAnchor),
            place.widthAnchor.constraint(equalToConstant: 20), place.heightAnchor.constraint(equalToConstant: 20),
            placeIcon.centerXAnchor.constraint(equalTo: place.centerXAnchor), placeIcon.centerYAnchor.constraint(equalTo: place.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), close.centerYAnchor.constraint(equalTo: head.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 20), close.heightAnchor.constraint(equalToConstant: 20),
            x.centerXAnchor.constraint(equalTo: close.centerXAnchor), x.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: head.leadingAnchor, constant: 12), title.centerYAnchor.constraint(equalTo: head.centerYAnchor),
            count.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 8), count.centerYAnchor.constraint(equalTo: head.centerYAnchor),
            head.topAnchor.constraint(equalTo: topAnchor), head.trailingAnchor.constraint(equalTo: trailingAnchor),
            head.heightAnchor.constraint(equalToConstant: 34),
            headLine.topAnchor.constraint(equalTo: head.bottomAnchor), headLine.leadingAnchor.constraint(equalTo: head.leadingAnchor),
            headLine.trailingAnchor.constraint(equalTo: trailingAnchor), headLine.heightAnchor.constraint(equalToConstant: 1),
        ])
        if top {
            // A strip over the panes: actions in the header row, the list below, a line along the bottom.
            stack.distribution = .fill
            NSLayoutConstraint.activate([
                left.leadingAnchor.constraint(equalTo: leadingAnchor), left.trailingAnchor.constraint(equalTo: trailingAnchor),
                left.bottomAnchor.constraint(equalTo: bottomAnchor), left.heightAnchor.constraint(equalToConstant: 1),
                head.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.centerYAnchor.constraint(equalTo: head.centerYAnchor), stack.trailingAnchor.constraint(equalTo: place.leadingAnchor, constant: -10),
                stack.leadingAnchor.constraint(greaterThanOrEqualTo: count.trailingAnchor, constant: 12),
                scroll.topAnchor.constraint(equalTo: headLine.bottomAnchor, constant: 2), scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), scroll.bottomAnchor.constraint(equalTo: left.topAnchor, constant: -2),
                empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor), empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
                empty.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            ])
            footLine.isHidden = true
            empty.stringValue = "Тягни сюди файли з панелей, пошуку чи Finder — і з відключених дисків теж. Тут лише посилання: нічого не рухається, поки не натиснеш дію."
            for b in buttons { b.title = b.title.replacingOccurrences(of: " все сюди", with: " сюди") }
            return
        }
        NSLayoutConstraint.activate([
            left.topAnchor.constraint(equalTo: topAnchor), left.bottomAnchor.constraint(equalTo: bottomAnchor),
            left.leadingAnchor.constraint(equalTo: leadingAnchor), left.widthAnchor.constraint(equalToConstant: 1),
            head.leadingAnchor.constraint(equalTo: left.trailingAnchor),
            count.trailingAnchor.constraint(lessThanOrEqualTo: place.leadingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: headLine.bottomAnchor, constant: 4), scroll.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), scroll.bottomAnchor.constraint(equalTo: footLine.topAnchor, constant: -4),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -20), empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            empty.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            footLine.leadingAnchor.constraint(equalTo: left.trailingAnchor), footLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            footLine.heightAnchor.constraint(equalToConstant: 1), footLine.bottomAnchor.constraint(equalTo: stack.topAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ r: NSRect) {
        T.bg.setFill(); bounds.fill()
        if dropping {
            let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: 6, yRadius: 6)
            p.lineWidth = 1.5; p.setLineDash([5, 3], count: 2, phase: 0)
            T.accent.setStroke(); p.stroke()
        }
    }

    var rows: [ShelfItem] { ctl?.state.rows ?? [] }
    var selectedIndexes: [Int] { isTop ? grid.selectionIndexPaths.map(\.item).sorted() : Array(table.selectedRowIndexes) }

    /// ⌘C on the shelf: the chosen files (or all of them when nothing is chosen) as files — paste them in Finder,
    /// Telegram, a pane (⌘V).
    @discardableResult
    func copyFiles(to pb: NSPasteboard = .general) -> Int {
        let pick = selectedIndexes.isEmpty ? Array(rows.indices) : selectedIndexes
        let urls = pick.compactMap { rows.indices.contains($0) && rows[$0].state == "here" ? URL(fileURLWithPath: rows[$0].path) as NSURL : nil }
        guard !urls.isEmpty else { NSSound.beep(); return 0 }
        pb.clearContents()
        pb.writeObjects(urls)
        ctl?.app?.noteStatus("Скопійовано з полиці: \(urls.count). ⌘V — вставити в панель, Finder чи Telegram")
        return urls.count
    }
    func selectAllItems() {
        if isTop { grid.selectAll(nil) } else { table.selectAll(nil) }
    }
    /// Is the keyboard on the shelf (for ⌘A / ⌘C in the main menu)?
    func hasFocus(_ r: NSResponder?) -> Bool { r === table || r === grid }

    func reload() {
        let s = ctl?.state
        let n = s?.rows.count ?? 0
        var t = n == 0 ? "" : "\(n)"
        if let s, s.bytes > 0 { t += " · \(T.size(s.bytes))" }
        if let s, s.drawer > 0 { t += " · ⧗\(s.drawer)" }
        count.stringValue = t
        empty.isHidden = n > 0
        buttons.forEach { $0.isEnabled = n > 0 }
        table.reloadData()
        if isTop {
            grid.reloadData()
            onWantsHeight?(ShelfGrid.height(for: n, width: max(bounds.width, 600)))
        }
    }

    // MARK: actions

    @objc private func copyHere() { ctl?.transfer(.copy) }
    @objc private func moveHere() { ctl?.transfer(.move) }
    @objc private func zip() { ctl?.zip() }
    @objc private func clear() { ctl?.clear() }
    @objc private func open() {
        let i = isTop ? (grid.selectionIndexPaths.first?.item ?? -1) : (table.clickedRow >= 0 ? table.clickedRow : table.selectedRow)
        if rows.indices.contains(i) { ctl?.reveal(rows[i]) }
    }
    func revealSelected() { open() }
    func removeSelected() {
        let paths = selectedIndexes.compactMap { rows.indices.contains($0) ? rows[$0].path : nil }
        if paths.isEmpty { NSSound.beep() } else { ctl?.remove(paths) }
    }
    func menu(row: Int) -> NSMenu? {
        guard rows.indices.contains(row) else { return nil }
        let pick = selectedIndexes.contains(row) ? selectedIndexes : [row]
        return ctl?.menu(for: pick.filter { rows.indices.contains($0) }.map { rows[$0] })
    }

    // MARK: drop

    static func adds(from pb: NSPasteboard) -> [ShelfAdd] {
        var out: [ShelfAdd] = []
        for item in pb.pasteboardItems ?? [] {
            if let s = item.string(forType: .rustliftHit), let a = try? JSONDecoder().decode(ShelfAdd.self, from: Data(s.utf8)) {
                out.append(a)
            } else if let s = item.string(forType: .fileURL), let u = URL(string: s) {
                out.append(ShelfAdd(path: u.standardizedFileURL.path))
            }
        }
        return out
    }

    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        let ok = !Self.adds(from: info.draggingPasteboard).isEmpty && info.draggingSource as? ShelfTable !== table
        dropping = ok
        return ok ? .link : []
    }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation { dropping ? .link : [] }
    override func draggingExited(_ info: NSDraggingInfo?) { dropping = false }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        dropping = false
        return (ctl?.add(Self.adds(from: info.draggingPasteboard)) ?? 0) >= 0
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HitRow() }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let r = rows[row]
        return r.state == "here" ? URL(fileURLWithPath: r.path) as NSURL : nil
    }
    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let v = NSView()
        let here = r.state == "here"
        let ic: NSImageView
        if here { ic = NSImageView(image: NSWorkspace.shared.icon(forFile: r.path)); ic.translatesAutoresizingMaskIntoConstraints = false }
        else { ic = symbol(r.is_dir ? "folder" : "doc", 13, T.off) }
        let name = label(r.name, T.ui(13, .medium), here ? T.fg : T.muted)
        let sub: String
        switch r.state {
        case "drawer": sub = "у шухляді · \(r.volume)"
        case "gone": sub = "нема на місці"
        default: sub = (r.volume.isEmpty ? "" : "\(r.volume) · ") + ((r.parent as NSString).lastPathComponent)
        }
        let subL = label(sub, T.ui(10.5), r.state == "drawer" ? T.accent : (r.state == "gone" ? T.bad : T.muted))
        [ic, name, subL].forEach(v.addSubview)
        NSLayoutConstraint.activate([
            ic.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 8), ic.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            ic.widthAnchor.constraint(equalToConstant: 20), ic.heightAnchor.constraint(equalToConstant: 20),
            name.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), name.topAnchor.constraint(equalTo: v.topAnchor, constant: 4),
            name.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -8),
            subL.leadingAnchor.constraint(equalTo: name.leadingAnchor), subL.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            subL.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -8),
        ])
        v.toolTip = r.path + "\nПравий клік — показати, прибрати; ⌫ — прибрати з полиці"
        v.setAccessibilityLabel("\(r.name), \(sub)")
        return v
    }
}

final class ShelfTable: NSTableView {
    weak var shelf: ShelfView?
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 51 || e.keyCode == 117 { shelf?.removeSelected(); return }   // ⌫ / ⌦
        if e.keyCode == 36 { openSel(); return }
        if e.modifierFlags.contains(.command), e.keyCode == 0 { selectAll(nil); return }      // ⌘A
        if e.modifierFlags.contains(.command), e.keyCode == 8 { shelf?.copyFiles(); return }  // ⌘C
        super.keyDown(with: e)
    }
    @objc func openSel() { if let a = doubleAction { NSApp.sendAction(a, to: target, from: self) } }
    /// A click on empty space below the rows also puts the keyboard here (⌘A ⌘C right away).
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); super.mouseDown(with: e) }
    override func menu(for e: NSEvent) -> NSMenu? {
        let r = row(at: convert(e.locationInWindow, from: nil))
        if r >= 0, !selectedRowIndexes.contains(r) { selectRowIndexes([r], byExtendingSelection: false) }
        return shelf?.menu(row: r)
    }
}

/// The shelf's header: dragged and let go, it tells where (window coordinates) — the shelf moves there.
final class ShelfHead: Fill {
    var onDrop: ((NSPoint) -> Void)?
    private var dragging = false
    override func mouseDown(with e: NSEvent) { dragging = false }
    override func mouseDragged(with e: NSEvent) { dragging = true; NSCursor.closedHand.set() }
    override func mouseUp(with e: NSEvent) {
        NSCursor.arrow.set()
        if dragging { onDrop?(e.locationInWindow) }
        dragging = false
    }
}

// MARK: - the strip on top: tiles (T22)

final class ShelfGrid: NSCollectionView {
    weak var shelf: ShelfView? { didSet { source.shelf = shelf } }
    /// Data source and delegate live in their own object: a collection view as its own delegate loops forever in AppKit.
    let source = ShelfGridSource()
    static let tile = NSSize(width: 240, height: 46)
    static let gap: CGFloat = 6

    /// Height the strip needs to show every tile without scrolling: header + rows, at most 4 rows (then it scrolls).
    static func height(for n: Int, width: CGFloat) -> CGFloat {
        let perRow = max(1, Int((width - 12 + gap) / (tile.width + gap)))
        let rows = max(1, min(4, Int(ceil(Double(max(n, 1)) / Double(perRow)))))
        return 36 + 12 + CGFloat(rows) * tile.height + CGFloat(rows - 1) * gap + 4
    }

    override func keyDown(with e: NSEvent) {
        let cmd = e.modifierFlags.contains(.command)
        switch e.keyCode {
        case 51, 117: shelf?.removeSelected()
        case 36: shelf?.revealSelected()
        case 0 where cmd: selectAll(nil)          // ⌘A
        case 8 where cmd: shelf?.copyFiles()      // ⌘C
        default: super.keyDown(with: e)
        }
    }
    /// A click on empty space puts the keyboard here, so ⌘A ⌘C work right away.
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: e)
        if e.clickCount == 2 { shelf?.revealSelected() }
    }
    override func menu(for e: NSEvent) -> NSMenu? {
        guard let ip = indexPathForItem(at: convert(e.locationInWindow, from: nil)) else { return nil }
        if !selectionIndexPaths.contains(ip) { selectionIndexPaths = [ip] }
        return shelf?.menu(row: ip.item)
    }

}

final class ShelfGridSource: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    weak var shelf: ShelfView?
    func collectionView(_ cv: NSCollectionView, numberOfItemsInSection s: Int) -> Int { shelf?.rows.count ?? 0 }
    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        let it = cv.makeItem(withIdentifier: ShelfTile.id, for: ip) as! ShelfTile
        if let r = shelf?.rows[ip.item] { it.set(r) }
        return it
    }
    func collectionView(_ cv: NSCollectionView, pasteboardWriterForItemAt ip: IndexPath) -> NSPasteboardWriting? {
        guard let r = shelf?.rows[ip.item], r.state == "here" else { return nil }
        return URL(fileURLWithPath: r.path) as NSURL
    }
}

final class ShelfTile: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("ShelfTile")
    private let ic = NSImageView()
    private let name = label("", T.ui(11.5, .medium), T.fg)
    private let sub = label("", T.ui(10.5), T.muted)
    override func loadView() {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.cornerRadius = 6
        v.layer?.backgroundColor = T.hover.cgColor
        ic.translatesAutoresizingMaskIntoConstraints = false
        [ic, name, sub].forEach(v.addSubview)
        NSLayoutConstraint.activate([
            ic.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 8), ic.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            ic.widthAnchor.constraint(equalToConstant: 22), ic.heightAnchor.constraint(equalToConstant: 22),
            name.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), name.topAnchor.constraint(equalTo: v.topAnchor, constant: 6),
            name.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -8),
            sub.leadingAnchor.constraint(equalTo: name.leadingAnchor), sub.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -8),
        ])
        view = v
    }
    func set(_ r: ShelfItem) {
        let here = r.state == "here"
        ic.image = here ? NSWorkspace.shared.icon(forFile: r.path) : NSImage(systemSymbolName: r.is_dir ? "folder" : "doc", accessibilityDescription: nil)
        name.stringValue = r.name
        name.textColor = here ? T.fg : T.muted
        sub.stringValue = r.state == "drawer" ? "у шухляді · \(r.volume)" : (r.state == "gone" ? "нема на місці" : (r.parent as NSString).lastPathComponent)
        view.toolTip = r.path + "\n⌘A — усе, ⌘C — скопіювати файли, ⌫ — прибрати з полиці"
        view.setAccessibilityLabel(r.name)
    }
    override var isSelected: Bool {
        didSet {
            view.layer?.backgroundColor = (isSelected ? T.sel : T.hover).cgColor
            view.layer?.borderWidth = isSelected ? 1.5 : 0
            view.layer?.borderColor = T.accent.cgColor
            name.textColor = isSelected ? T.selFg : T.fg
        }
    }
}

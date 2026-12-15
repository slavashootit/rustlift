// T19 «Вкладки як у Finder»: a tab drags to the other pane, to another window, or out of the window — then it
// becomes a window of its own. Torn-off windows hold one pane with tabs; menus and keys act on them as on the main
// window's active pane.
import AppKit

enum TabDrag {
    static let type = NSPasteboard.PasteboardType("ua.slava.rustlift.tab")
    /// The tab being dragged (one drag at a time, inside this process).
    static var source: (pane: Pane, index: Int)?
    static var windows: [TornWindow] = []

    /// A tab dropped onto a strip: moved there (or reordered within its own pane).
    @discardableResult
    static func drop(onto pane: Pane, atX x: CGFloat) -> Bool {
        guard let (src, i) = source else { return false }
        let j = pane.tabInsertIndex(atX: x)
        if src === pane { pane.moveTab(from: i, to: j); return true }
        guard let t = src.takeTab(at: i) else { return false }
        pane.insertTab(t, at: j)
        (NSApp.delegate as? AppDelegate)?.paneActivated(pane)
        pane.focusContent()
        return true
    }

    /// The tab out of its pane into a new window whose top-left is near `p` (screen coordinates).
    @discardableResult
    static func tearOff(from pane: Pane, index i: Int, at p: NSPoint) -> TornWindow? {
        guard let t = pane.takeTab(at: i) else { return nil }
        let w = TornWindow(tab: t, at: p)
        windows.append(w)
        w.makeKeyAndOrderFront(nil)
        return w
    }
}

/// The tab row behind the tabs: takes dropped tabs.
final class TabStrip: Fill {
    weak var pane: Pane?
    override init(_ c: NSColor) { super.init(c); registerForDraggedTypes([TabDrag.type]) }
    required init?(coder: NSCoder) { fatalError() }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { marker(s) }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation { marker(s) }
    override func draggingExited(_ s: NSDraggingInfo?) { pane?.hideDropMarker() }
    /// T29: while a tab is over the strip, an amber marker shows where it lands and follows the cursor like rubber.
    private func marker(_ s: NSDraggingInfo) -> NSDragOperation {
        guard TabDrag.source != nil, let pane else { return [] }
        pane.showDropMarker(atX: pane.convert(s.draggingLocation, from: nil).x)
        return .move
    }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        guard let pane else { return false }
        pane.hideDropMarker()
        return TabDrag.drop(onto: pane, atX: pane.convert(s.draggingLocation, from: nil).x)
    }
}

/// A window of its own for a torn-off tab: a full Rustlift window in miniature — toolbar (back, forward, view),
/// the side menu (favourites, trash, disks), one pane with tabs and the status bar. More tabs can be dropped in or added with ⌘T.
final class TornWindow: NSWindow, NSWindowDelegate {
    let pane: Pane
    let side = Sidebar()
    var panes: [Pane] { [pane] }
    private let modes = NSStackView()
    private let statusLeft = label("", T.digits(11.5), T.muted)
    private let statusRight = label("", T.digits(11.5), T.muted)

    init(tab: Tab, at p: NSPoint) {
        pane = Pane(start: tab.url)
        let size = NSSize(width: 1100, height: 640)
        let frame = NSRect(x: p.x - 60, y: p.y - size.height + 20, width: size.width, height: size.height)
        super.init(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        titlebarAppearsTransparent = true
        titleVisibility = .hidden   // the toolbar is the title bar; the name still shows in Mission Control and the Window menu
        title = SmartPane.title(tab.url) ?? tab.url.lastPathComponent
        backgroundColor = T.bg
        minSize = NSSize(width: 640, height: 360)
        delegate = self
        let app = NSApp.delegate as? AppDelegate
        let root = Fill(T.bg)
        contentView = root

        // Toolbar: the traffic lights sit on its left, then back / forward and the view modes.
        let bar = Fill(T.chrome), barLine = Fill(T.line)
        bar.addSubview(barLine)
        let back = Hit(), fwd = Hit()
        func nav(_ h: Hit, _ icon: String, _ tip: String, _ act: @escaping () -> Void) {
            h.hoverColor = T.hover; h.radius = 5; h.toolTip = tip; h.onClick = act; h.springy = true
            h.setAccessibilityLabel(tip); h.setAccessibilityRole(.button)
            let i = symbol(icon, 13, T.muted)
            h.addSubview(i)
            NSLayoutConstraint.activate([h.widthAnchor.constraint(equalToConstant: 28), h.heightAnchor.constraint(equalToConstant: 26),
                                         i.centerXAnchor.constraint(equalTo: h.centerXAnchor), i.centerYAnchor.constraint(equalTo: h.centerYAnchor)])
        }
        nav(back, "chevron.left", "Назад (⌘[)") { [weak self] in self?.pane.back() }
        nav(fwd, "chevron.right", "Вперед (⌘])") { [weak self] in self?.pane.forward() }
        modes.orientation = .horizontal
        modes.spacing = 2
        [back, fwd, modes].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview($0) }

        let status = Fill(T.chrome), statusLine = Fill(T.line)
        [statusLine, statusLeft, statusRight].forEach(status.addSubview)

        [bar, side, pane, status].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; root.addSubview($0) }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor), bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 52),
            barLine.leadingAnchor.constraint(equalTo: bar.leadingAnchor), barLine.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            barLine.bottomAnchor.constraint(equalTo: bar.bottomAnchor), barLine.heightAnchor.constraint(equalToConstant: 1),
            back.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 84), back.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            fwd.leadingAnchor.constraint(equalTo: back.trailingAnchor, constant: 2), fwd.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            modes.leadingAnchor.constraint(equalTo: fwd.trailingAnchor, constant: 14), modes.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            side.topAnchor.constraint(equalTo: bar.bottomAnchor), side.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            side.bottomAnchor.constraint(equalTo: status.topAnchor), side.widthAnchor.constraint(equalToConstant: 220),
            pane.topAnchor.constraint(equalTo: bar.bottomAnchor), pane.leadingAnchor.constraint(equalTo: side.trailingAnchor),
            pane.trailingAnchor.constraint(equalTo: root.trailingAnchor), pane.bottomAnchor.constraint(equalTo: status.topAnchor),

            status.leadingAnchor.constraint(equalTo: root.leadingAnchor), status.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor), status.heightAnchor.constraint(equalToConstant: 26),
            statusLine.topAnchor.constraint(equalTo: status.topAnchor), statusLine.leadingAnchor.constraint(equalTo: status.leadingAnchor),
            statusLine.trailingAnchor.constraint(equalTo: status.trailingAnchor), statusLine.heightAnchor.constraint(equalToConstant: 1),
            statusLeft.leadingAnchor.constraint(equalTo: status.leadingAnchor, constant: 14), statusLeft.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            statusRight.trailingAnchor.constraint(equalTo: status.trailingAnchor, constant: -14), statusRight.centerYAnchor.constraint(equalTo: status.centerYAnchor),
        ])
        for l in [statusLeft, statusRight] { l.translatesAutoresizingMaskIntoConstraints = false }

        // The side menu goes to this window's pane; disks, library and jobs are the app's own.
        if let app {
            pane.host = app
            side.library = app.library
            side.pending = app.pending
            side.indexStatus = app.sidebar.indexStatus
            side.cassetteMenu = app.sidebar.cassetteMenu
            side.onSpace = app.sidebar.onSpace
            side.onConnect = app.sidebar.onConnect
            side.onServer = app.sidebar.onServer
            side.shareMenu = app.sidebar.shareMenu
            side.serverMenu = app.sidebar.serverMenu
            side.onTool = app.sidebar.onTool
            side.onDrop = { [weak app] urls, dir, move in app?.transfer(urls, to: dir, kind: move ? .move : .copy) }
            side.onEject = { [weak app, weak side] url in
                guard let app, let v = side?.volumes.first(where: { $0.path == url.path }) else { return }
                app.ejector.eject(v)
            }
        }
        side.onOpen = { [weak self] url in self?.pane.go(url); self?.pane.focusContent() }
        pane.adopt(tab)
        refreshChrome()
    }

    /// A click in this window makes its pane the active one first, so favourites, ⌘-keys and the menus act here.
    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown || e.type == .rightMouseDown { (NSApp.delegate as? AppDelegate)?.paneActivated(pane) }
        super.sendEvent(e)
    }

    /// Title, side menu highlight, view buttons and status bar follow the pane.
    func refreshChrome() {
        title = SmartPane.title(pane.tab.url) ?? pane.tab.url.lastPathComponent
        side.current = pane.tab.url
        modes.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let mode = pane.tab.mode
        func btn(_ icon: String, _ tip: String, _ m: ViewMode) {
            modes.addArrangedSubview(app.toolButton(icon, tip, on: mode == m) { [weak self] in self?.pane.setMode(m); self?.refreshChrome() })
        }
        btn("list.bullet", "Список (⌘1)", .list)
        if Prefs.on(.media) { btn("film", "Медіа: великі мініатюри з прокруткою кадрів (⌘3)", .media) }
        btn("square.grid.2x2", "Плитка (⌘2)", .grid)
        let st = app.statusText(for: pane)
        statusLeft.stringValue = st.left
        statusRight.stringValue = st.right
    }

    func windowDidBecomeKey(_ n: Notification) {
        (NSApp.delegate as? AppDelegate)?.paneActivated(pane)
        refreshChrome()
    }

    func windowWillClose(_ n: Notification) {
        TabDrag.windows.removeAll { $0 === self }
        (NSApp.delegate as? AppDelegate)?.saveSession()
        if let app = NSApp.delegate as? AppDelegate, app.active === pane, let l = app.left { app.paneActivated(l) }
    }

    func windowDidMove(_ n: Notification) { (NSApp.delegate as? AppDelegate)?.saveSession() }
    func windowDidEndLiveResize(_ n: Notification) { (NSApp.delegate as? AppDelegate)?.saveSession() }

}

// MARK: - selftest (T19)

func t19Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T19")
    let a = dir.appendingPathComponent("А"), b = dir.appendingPathComponent("Б"), c = dir.appendingPathComponent("В")
    for d in [a, b, c] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
    Prefs.load(dir.appendingPathComponent("settings.json").path)
    let left = Pane(start: a), right = Pane(start: c)
    left.newTab(); left.go(b)                       // left: А, Б (Б active)
    // The disk menu's «Відкрити в новій вкладці»: a new current tab; the same folder twice is not duplicated.
    let side = Pane(start: a)
    let vol = Volume(uuid: "T", name: "Т", path: c.path, total: 0, free: 0, fs: "APFS", removable: true, online: true, last_seen: 0)
    let menu = EjectController().menu(for: vol, open: {}, openTab: { side.showInNewTab(c) }, space: {}, reindex: {}, forget: {})
    let row = menu.indexOfItem(withTitle: "Відкрити в новій вкладці")
    if row >= 0 { menu.performActionForItem(at: row) }
    let opened = side.tabs.map(\.url.lastPathComponent) == ["А", "В"] && side.tab.url.lastPathComponent == "В"
    side.selectTab(0)
    side.showInNewTab(c)
    check("диск у боковому меню: «Відкрити в новій вкладці»", row >= 0 && opened && side.tabs.count == 2 && side.tab.url.lastPathComponent == "В",
          "рядок \(row), вкладки \(side.tabs.map(\.url.lastPathComponent))")
    // When a plugged disk is walked again: not after a few hours with nothing changed.
    let old: Int64 = 5 * 3600, at: Int64 = 1_000_000, gb: Int64 = 1 << 30
    func stale(_ age: Int64, _ mark: [Int]?, _ used: Int64) -> Bool {
        AppDelegate.IndexPolicy.stale(removable: true, age: age, scannedAt: at, mark: mark, used: used)
    }
    let same = [Int(100 * gb), Int(at - 60)]
    check("індекс: зовнішній диск перечитується лише після змін або раз на тиждень",
          !stale(old, same, 100 * gb) && stale(old, same, 101 * gb) && stale(8 * 86400, same, 100 * gb) && !stale(60, same, 101 * gb)
              && stale(old, nil, 100 * gb) && stale(old, [Int(100 * gb), Int(at + 60)], 100 * gb), "")
    func work(_ age: Int64, _ used: Int64) -> Bool {
        AppDelegate.IndexPolicy.stale(removable: true, work: true, age: age, scannedAt: at, mark: same, used: used)
    }
    check("індекс: робочий диск — після великих змін (понад 1 ГБ) або раз на 6 годин",
          !work(old, 100 * gb + (500 << 20)) && work(old, 102 * gb) && work(6 * 3600, 100 * gb) && !work(60, 102 * gb), "")
    // Into the other pane: the tab moves (with its history), the source keeps the rest.
    TabDrag.source = (left, 1)
    TabDrag.drop(onto: right, atX: -1)       // no layout here: -1 = before the first tab
    let moved = left.tabs.map(\.url.lastPathComponent) == ["А"] && right.tabs.map(\.url.lastPathComponent) == ["Б", "В"]
        && right.tab.url.lastPathComponent == "Б" && right.tab.history.count == 2
    // Same pane: reordered.
    TabDrag.source = (right, 0)
    right.moveTab(from: 0, to: 2)
    let reordered = right.tabs.map(\.url.lastPathComponent) == ["В", "Б"]
    // The last tab of a pane goes out as a copy: a pane is never empty.
    TabDrag.source = (left, 0)
    TabDrag.drop(onto: right, atX: -1)
    let lastStays = left.tabs.count == 1 && right.tabs.count == 3
    // Out of every window → its own window with that tab; ⌘W closes it and it is forgotten.
    let w = TabDrag.tearOff(from: right, index: 2, at: NSPoint(x: 300, y: 600))
    let torn = w?.pane.tabs.map(\.url.lastPathComponent) == ["Б"] && right.tabs.count == 2 && TabDrag.windows.count == 1
    // A tab dropped into a torn-off window joins it.
    TabDrag.source = (right, 0)
    if let w { TabDrag.drop(onto: w.pane, atX: 9999) }
    let joined = w?.pane.tabs.count == 2
    w?.close()
    TabDrag.source = nil
    check("вкладки: перетягування в іншу панель (з історією), порядок у своїй, остання лишається, геть з вікна — окреме вікно, у нього можна докинути",
          moved && reordered && lastStays && torn && joined && TabDrag.windows.isEmpty,
          "у панель \(moved), порядок \(reordered), остання \(lastStays), вікно \(torn), докинуто \(joined)")

    // Shelf as a strip on top: built horizontally, the place is remembered.
    Prefs.update("shelf") { $0.ui.shelf = "top" }
    let sv = ShelfView()
    sv.frame = NSRect(x: 0, y: 0, width: 900, height: 150)
    sv.layoutSubtreeIfNeeded()
    let stacks = sv.subviews.compactMap { $0 as? NSStackView }
    let horizontal = stacks.first?.orientation == .horizontal
    Prefs.load(Prefs.file)
    check("кошик збирання: смуга зверху (дії в рядку заголовка), місце пам'ятається", horizontal && Prefs.s.ui.shelf == "top",
          "смуга \(horizontal), збережено «\(Prefs.s.ui.shelf)»")
    // T22: tiles fill the strip first (rows grow with the files, scroll only after 4 rows); ⌘A ⌘C copy the files.
    let ctl = ShelfController()
    let shelfFile = dir.appendingPathComponent("shelf.json").path
    let files = (1...5).map { dir.appendingPathComponent("кадр \($0).jpg") }
    for f in files { fm.createFile(atPath: f.path, contents: Data("x".utf8)) }
    ctl.open(shelfFile)
    ctl.add(urls: files)
    let tiles = ShelfView(); tiles.ctl = ctl; ctl.view = tiles
    let tw = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 160), styleMask: [.borderless], backing: .buffered, defer: false)
    tw.isReleasedWhenClosed = false
    tw.contentView = tiles
    tw.layoutIfNeeded()
    tiles.reload()
    tw.layoutIfNeeded()
    let pb = NSPasteboard(name: NSPasteboard.Name("rustlift-selftest-\(getpid())"))
    let all = tiles.copyFiles(to: pb)           // nothing chosen = everything
    tiles.selectAllItems()
    let chosen = tiles.selectedIndexes.count
    let pasted = (pb.readObjects(forClasses: [NSURL.self]) as? [URL])?.count ?? 0
    pb.releaseGlobally()
    tw.close()
    let h1 = ShelfGrid.height(for: 3, width: 1000), h2 = ShelfGrid.height(for: 9, width: 1000), h9 = ShelfGrid.height(for: 200, width: 1000)
    check("кошик збирання зверху: плитки заповнюють смугу (росте з файлами, прокрутка лише після 4 рядів), ⌘A — усе, ⌘C — файли (без вибору — усі)",
          all == 5 && pasted == 5 && chosen == 5 && h1 < h2 && h9 == ShelfGrid.height(for: 400, width: 1000),
          "скопійовано \(all), у буфері \(pasted), ⌘A \(chosen), висота 3→\(Int(h1)) 9→\(Int(h2)) 200→\(Int(h9))")
    Prefs.update("shelf") { $0.ui.shelf = "right" }
    trashSelftest(base: base, check: check)
}

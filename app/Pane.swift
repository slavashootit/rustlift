// One file pane: tabs, breadcrumbs, list or grid, live refresh, drag and drop.
import AppKit
import QuickLookThumbnailing

protocol PaneHost: AnyObject {
    func paneActivated(_ p: Pane)
    func paneChanged(_ p: Pane)
    func transfer(_ urls: [URL], to dir: URL, kind: Core.Kind)
    func toggleQuickLook()
    func otherPane(of p: Pane) -> Pane
    func showError(_ text: String)
    /// Tab: the other pane — shown in place of this one when a narrow window keeps only one (T23.1).
    func tabToOther(from p: Pane)
}

enum ViewMode { case list, media, grid }

final class Tab {
    var history: [URL]
    var index = 0
    var mode: ViewMode = .list
    // Date, newest first: the user's main way of looking at a folder.
    var sortKey = "mtime"
    var ascending = false
    init(_ url: URL) { history = [url] }
    var url: URL { history[index] }
}

final class Pane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate {
    weak var host: PaneHost?
    private(set) var tabs: [Tab]
    private(set) var tabIndex = 0
    var tab: Tab { tabs[tabIndex] }
    var showHidden = false
    var isActive = false { didSet { tabBar.needsLayout = true; rebuildTabs() } }
    private(set) var entries: [Entry] = []
    /// Set while this tab shows the inside of an archive (T16): its file and the folder inside it.
    private(set) var archive: ArcSplit?
    private var askedPassword = false
    /// The last folder written to the history (T13), so a reload is not another visit.
    private var lastVisit = ""
    private(set) var media: [String: MediaInfo] = [:]
    private var probeGeneration = 0
    private static let probeQueue = DispatchQueue(label: "rustlift.probe", qos: .userInitiated)
    private static let mediaColumns = ["dur", "res", "fps", "codec"]

    private let tabBar = NSStackView()
    /// T29: the active tab's backing glides to the new tab (two edges on two springs) and a rubber marker follows a dragged tab.
    private let tabPill = StretchBar(vertical: false, color: T.bg, radius: 4)
    private let pillAccent = NSView()
    private let dropMarker = StretchBar(vertical: false, color: T.accent, radius: 1)
    private var pillAnimate = false
    private var lastPillIndex = -1
    private var pillWanted = false
    /// For the selftest: where the tab pill stands (or goes), and whether the rubber marker shows.
    var tabAccentWidths: (accent: CGFloat, pill: CGFloat) { (pillAccent.frame.width, tabPill.frame.width) }
    var tabPillState: (lo: CGFloat, hi: CGFloat, placed: Bool, moving: Bool) { (tabPill.targets.0, tabPill.targets.1, tabPill.placed, tabPill.isMoving) }
    var dropMarkerShown: Bool { !dropMarker.isHidden }
    func tabButtonFrame(_ i: Int) -> NSRect? {
        let b = Array(tabBar.arrangedSubviews.dropLast())
        return b.indices.contains(i) ? convert(b[i].frame, from: tabBar) : nil
    }
    var glideState: (placed: Bool, hidden: Bool, on: Bool, frame: NSRect, moving: Bool) { (glide.placed, glide.isHidden, table.glideOn, glide.frame, glide.isMoving) }
    func rowRect(_ i: Int) -> NSRect { table.rect(ofRow: i) }
    func rowViewForTest(_ i: Int) -> NSView? { table.rowView(atRow: i, makeIfNecessary: false) }
    func selectRows(_ r: IndexSet) { table.selectRowIndexes(r, byExtendingSelection: false) }
    var maxFileSize: UInt64 { maxFile }
    /// T29: the selection of the list is one bar under the rows that stretches from row to row.
    let glide = StretchBar(vertical: true, color: T.sel)
    /// T29: grey rows while a slow folder loads (only past 150 ms), the generation of the running load, a selection asked meanwhile.
    private let skeleton = SkeletonView()
    private var skeletonTop: NSLayoutConstraint?
    private var loadGen = 0
    /// The open folder is on a server: nothing in it is read or asked about on the main thread, and no media info by itself.
    private(set) var remote = false
    /// How long a server may keep silent before the pane says so and offers to connect again.
    static var silentServer: TimeInterval = 12
    private var loading = false
    private var pendingSelect: Set<String>?
    /// The biggest file of the folder: the size bar is a share of it (T29).
    private var maxFile: UInt64 = 0
    private let crumbs = PassStack()
    /// T18: the empty part of the address row; a click there swaps the crumbs for the full path, selected.
    private let crumbArea = Hit()
    let pathField = PathField()
    /// True while the columns are being set from the preset (their move/resize callbacks are not the user).
    private var applyingColumns = false
    private let table = FileTable()
    private let grid = FileGrid()
    private let tableScroll = TileScroll()
    private let gridScroll = NSScrollView()
    private let emptyLabel = label("", T.ui(13), T.muted)
    /// Shown under the empty-folder text when macOS keeps us out (the Trash without Full Disk Access).
    private static let accessTip = "Системні параметри → Приватність і безпека → Повний доступ до диска. Увімкни Rustlift, потім перезапусти його"
    let accessButton = NSButton(title: "Відкрити налаштування доступу", target: nil, action: nil)
    private var watcher: DispatchSourceFileSystemObject?
    private var thumbs = NSCache<NSString, NSImage>()

    /// This pane's own column preset (T23.2: a preset applies to the pane it was chosen in); nil = the default.
    var presetName: String? {
        didSet {
            if let presetKey { UserDefaults.standard.set(presetName, forKey: "columnPreset." + presetKey) }
            if presetName != oldValue { applyColumns() }
        }
    }
    /// Where the main window's panes remember their preset across launches ("left" / "right").
    var presetKey: String? {
        didSet { if let presetKey { presetName = UserDefaults.standard.string(forKey: "columnPreset." + presetKey) ?? Prefs.s.ui.preset } }
    }

    init(start: URL) {
        tabs = [Tab(start)]
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = T.bg.cgColor
        buildChrome()
        buildTable()
        buildGrid()
        load()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: layout

    private func buildChrome() {
        let tabsBg = TabStrip(T.chrome)
        tabsBg.pane = self
        let tabsLine = Fill(T.line)
        tabBar.orientation = .horizontal
        tabBar.spacing = 2
        tabBar.alignment = .bottom
        tabBar.setClippingResistancePriority(.defaultLow, for: .horizontal) // many tabs don't hold the pane wide either
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        crumbs.orientation = .horizontal
        crumbs.spacing = 2
        // A long path must never hold the pane wide (the divider stuck, the left pane drawn under the right one):
        // middle folders step aside first, the disk and the current folder stay; the rest is clipped (T23.1).
        crumbs.setClippingResistancePriority(.defaultLow, for: .horizontal)
        crumbs.translatesAutoresizingMaskIntoConstraints = false
        let crumbLine = Fill(T.lineSoft)
        crumbArea.toolTip = "Клікни — повний шлях, виділений для ⌘C. Можна вписати свій шлях і натиснути ↵"
        crumbArea.accessibleName = "Повний шлях"
        crumbArea.onClick = { [weak self] in self?.showPathField() }
        crumbArea.contextMenu = { [weak self] in
            guard let self else { return nil }
            let m = NSMenu()
            m.addItem(ClosureItem(title: "Копіювати повний шлях", key: "") { [weak self] in
                guard let self else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(self.tab.url.path, forType: .string)
                (NSApp.delegate as? AppDelegate)?.note("Скопійовано: \(self.tab.url.path)")
            })
            m.addItem(ClosureItem(title: "Редагувати шлях", key: "") { [weak self] in self?.showPathField() })
            return m
        }
        pathField.isHidden = true
        pathField.onDone = { [weak self] text in self?.pathEntered(text) }
        pathField.onCancel = { [weak self] in self?.hidePathField() }
        emptyLabel.maximumNumberOfLines = 0
        emptyLabel.lineBreakMode = .byWordWrapping
        emptyLabel.alignment = .center
        emptyLabel.preferredMaxLayoutWidth = 420
        accessButton.bezelStyle = .rounded
        accessButton.controlSize = .large
        accessButton.translatesAutoresizingMaskIntoConstraints = false
        accessButton.isHidden = true
        accessButton.toolTip = Self.accessTip
        accessButton.target = self
        accessButton.action = #selector(openAccessSettings)
        [tabsBg, tabsLine, tabBar, crumbArea, crumbs, pathField, crumbLine, tableScroll, gridScroll, emptyLabel, accessButton].forEach(addSubview)
        addSubview(tabPill, positioned: .above, relativeTo: tabsLine)
        pillAccent.wantsLayer = true
        tabPill.addSubview(pillAccent)
        // The amber line is exactly as wide as the pill at every step of its stretch.
        tabPill.onApply = { [weak self] size in
            self?.pillAccent.frame = NSRect(x: 0, y: max(0, size.height - 2), width: size.width, height: 2)
        }
        addSubview(dropMarker, positioned: .above, relativeTo: tabBar)
        skeleton.translatesAutoresizingMaskIntoConstraints = false
        skeleton.isHidden = true
        addSubview(skeleton, positioned: .above, relativeTo: gridScroll)
        let skTop = skeleton.topAnchor.constraint(equalTo: crumbLine.bottomAnchor)
        skeletonTop = skTop
        NSLayoutConstraint.activate([
            skTop, skeleton.bottomAnchor.constraint(equalTo: bottomAnchor),
            skeleton.leadingAnchor.constraint(equalTo: leadingAnchor), skeleton.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        for s in [tableScroll, gridScroll] {
            s.wantsLayer = true   // T29: the folder's content slides in as a layer
            s.translatesAutoresizingMaskIntoConstraints = false
            s.drawsBackground = false
            s.hasVerticalScroller = true
            s.autohidesScrollers = true
            s.scrollerStyle = .overlay
            s.automaticallyAdjustsContentInsets = false
            NSLayoutConstraint.activate([
                s.topAnchor.constraint(equalTo: crumbLine.bottomAnchor), s.bottomAnchor.constraint(equalTo: bottomAnchor),
                s.leadingAnchor.constraint(equalTo: leadingAnchor), s.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            tabsBg.topAnchor.constraint(equalTo: topAnchor), tabsBg.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabsBg.trailingAnchor.constraint(equalTo: trailingAnchor), tabsBg.heightAnchor.constraint(equalToConstant: 34),
            tabsLine.topAnchor.constraint(equalTo: tabsBg.bottomAnchor), tabsLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabsLine.trailingAnchor.constraint(equalTo: trailingAnchor), tabsLine.heightAnchor.constraint(equalToConstant: 1),
            tabBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), tabBar.bottomAnchor.constraint(equalTo: tabsBg.bottomAnchor),
            tabBar.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8), tabBar.heightAnchor.constraint(equalToConstant: 28),
            crumbs.topAnchor.constraint(equalTo: tabsLine.bottomAnchor), crumbs.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            crumbs.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10), crumbs.heightAnchor.constraint(equalToConstant: 32),
            crumbArea.topAnchor.constraint(equalTo: tabsLine.bottomAnchor), crumbArea.leadingAnchor.constraint(equalTo: leadingAnchor),
            crumbArea.trailingAnchor.constraint(equalTo: trailingAnchor), crumbArea.bottomAnchor.constraint(equalTo: crumbLine.topAnchor),
            pathField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), pathField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            pathField.centerYAnchor.constraint(equalTo: crumbs.centerYAnchor), pathField.heightAnchor.constraint(equalToConstant: 24),
            crumbLine.topAnchor.constraint(equalTo: crumbs.bottomAnchor), crumbLine.leadingAnchor.constraint(equalTo: leadingAnchor),
            crumbLine.trailingAnchor.constraint(equalTo: trailingAnchor), crumbLine.heightAnchor.constraint(equalToConstant: 1),
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor), emptyLabel.topAnchor.constraint(equalTo: crumbLine.bottomAnchor, constant: 40),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            accessButton.centerXAnchor.constraint(equalTo: centerXAnchor), accessButton.topAnchor.constraint(equalTo: emptyLabel.bottomAnchor, constant: 14),
        ])
    }

    private func buildTable() {
        table.pane = self
        table.backgroundColor = .clear
        table.style = .plain
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.gridStyleMask = []
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = false
        table.headerView = FileHeader()
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        table.draggingDestinationFeedbackStyle = .regular
        table.addSubview(glide)
        for (id, title) in Columns.titles {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = 60
            c.minWidth = id == "name" ? 120 : 30
            c.headerCell = HeaderCell(textCell: title)
            c.headerToolTip = "Правий клік — колонки й пресети; перетягни заголовок, щоб змінити порядок; подвійний клік на межі — ширина за змістом"
            // First click on a date or a number column: newest / biggest first.
            c.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "kind" || id == "codec")
            if id != "name" { c.headerCell.alignment = Columns.right.contains(id) ? .right : .left }
            // Every column keeps the width it was given (the preset), «Назва» too: no column swells by itself (T18.1).
            c.resizingMask = [.userResizingMask]
            table.addTableColumn(c)
        }
        table.allowsColumnReordering = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        tableScroll.hasHorizontalScroller = true
        applyColumns()
        tableScroll.documentView = table
        // A legacy (mouse) scroller appears once the list is longer than the pane: «Назва» refits, no sideways scroll.
        tableScroll.onTile = { [weak self] in self?.fitNameColumn() }
    }

    private func buildGrid() {
        grid.pane = self
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 168, height: 150)
        layout.minimumInteritemSpacing = 10
        layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        grid.collectionViewLayout = layout
        grid.backgroundColors = [.clear]
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.dataSource = self
        grid.delegate = self
        grid.register(GridItem.self, forItemWithIdentifier: GridItem.id)
        grid.registerForDraggedTypes([.fileURL])
        grid.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        gridScroll.documentView = grid
    }

    // MARK: tabs and crumbs

    private func rebuildTabs() {
        tabBar.arrangedSubviews.forEach { $0.removeFromSuperview() }
        pillAnimate = lastPillIndex >= 0 && lastPillIndex != tabIndex
        pillWanted = true
        for (i, t) in tabs.enumerated() {
            let b = TabButton(title: displayName(t.url), on: i == tabIndex, accent: false, pill: true)
            b.onClick = { [weak self] in self?.selectTab(i) }
            b.dragSource = { [weak self] in self.map { ($0, i) } }
            b.toolTip = (SmartPane.title(t.url) ?? t.url.path) + "\nПеретягни: в іншу панель, інше вікно або геть з вікна — окреме вікно"
            tabBar.addArrangedSubview(b)
        }
        let plus = TabButton(title: "+", on: false, accent: false)
        plus.toolTip = "Нова вкладка (⌘T)"
        plus.onClick = { [weak self] in self?.newTab() }
        tabBar.addArrangedSubview(plus)
        placeTabPill()
    }

    /// The backing of the active tab (and its amber bar in the active pane) goes to the active button. A changed tab →
    /// the pill stretches there; a changed title or a resize → it just stands where the button is.
    private func placeTabPill() {
        tabBar.layoutSubtreeIfNeeded()
        let buttons = tabBar.arrangedSubviews.dropLast()
        guard buttons.indices.contains(buttons.startIndex + tabIndex), bounds.width > 0 else { return }
        let b = buttons[buttons.startIndex + tabIndex]
        let r = convert(b.frame, from: tabBar)
        guard r.width > 1 else { return }
        tabPill.color = T.bg
        tabPill.cross = (tabBar.frame.minY, tabBar.frame.height)
        pillAccent.layer?.backgroundColor = T.accent.cgColor
        pillAccent.isHidden = !isActive
        let animate = pillAnimate
        pillAnimate = false
        lastPillIndex = tabIndex
        let (lo, hi) = tabPill.targets
        if tabPill.placed, abs(lo - r.minX) < 0.5, abs(hi - r.maxX) < 0.5 { return }
        tabPill.move(r.minX, r.maxX, animated: animate && tabPill.placed)
    }

    // MARK: the rubber marker of a dragged tab (T29)

    /// A tab is dragged over the strip: an amber marker marks the place and follows the cursor like rubber.
    func showDropMarker(atX x: CGFloat) {
        let buttons = Array(tabBar.arrangedSubviews.dropLast())
        guard !buttons.isEmpty else { return }
        let i = tabInsertIndex(atX: x)
        let edge: CGFloat = i < buttons.count ? convert(buttons[i].frame, from: tabBar).minX : convert(buttons[buttons.count - 1].frame, from: tabBar).maxX
        dropMarker.color = T.accent
        dropMarker.leadSpec = .dragLead; dropMarker.trailSpec = .dragTrail
        dropMarker.cross = (tabBar.frame.minY + 4, 20)
        dropMarker.move(edge - 1, edge + 1, animated: true)
    }

    func hideDropMarker() { dropMarker.hide() }

    private func rebuildCrumbs() {
        if !pathField.isHidden { hidePathField() }
        crumbs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var parts: [URL] = []
        var u = tab.url.std
        let smart = SmartPane.isSmart(u)
        let volumeRoot = remote ? Servers.remoteRoot(of: u.path).map { URL(fileURLWithPath: $0, isDirectory: true) } : (try? u.resourceValues(forKeys: [.volumeURLKey]))?.volume?.std
        while true {
            parts.insert(u, at: 0)
            if smart || u.path == "/" || u == volumeRoot || (remote && u.path == volumeRoot?.path) { break }
            u = u.deletingLastPathComponent()
        }
        for (i, p) in parts.enumerated() {
            let last = i == parts.count - 1
            let h = Hit()
            h.hoverColor = T.hover
            h.onClick = { [weak self] in
                guard let self else { return }
                self.host?.paneActivated(self)
                self.go(p)
            }
            let l = label(displayName(p), T.ui(12, last ? .medium : .regular), last ? T.fg : T.muted)
            h.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 4), l.trailingAnchor.constraint(equalTo: h.trailingAnchor, constant: -4),
                l.centerYAnchor.constraint(equalTo: h.centerYAnchor), h.heightAnchor.constraint(equalToConstant: 22),
            ])
            crumbs.addArrangedSubview(h)
            // Folders nearer the disk go first when the pane is narrow; the disk and the current folder stay.
            let keep: NSStackView.VisibilityPriority = (i == 0 || last) ? .mustHold : NSStackView.VisibilityPriority(rawValue: Float(100 + i * 10))
            crumbs.setVisibilityPriority(keep, for: h)
            if last { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); l.lineBreakMode = .byTruncatingTail }
            if !last {
                let sep = label("›", T.ui(11.5), T.off)
                crumbs.addArrangedSubview(sep)
                crumbs.setVisibilityPriority(i == 0 ? .mustHold : NSStackView.VisibilityPriority(rawValue: Float(100 + i * 10)), for: sep)
            }
        }
    }

    private func displayName(_ u: URL) -> String {
        if let t = SmartPane.title(u) { return t }
        if u.path == "/" { return (try? u.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? "Macintosh HD" }
        if Servers.isRemote(u.path) { return u.lastPathComponent.precomposedStringWithCanonicalMapping }
        let localized = (try? u.resourceValues(forKeys: [.localizedNameKey]))?.localizedName
        return (localized ?? FileManager.default.displayName(atPath: u.path)).precomposedStringWithCanonicalMapping
    }

    func selectTab(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        let from = tabIndex
        tabIndex = i
        host?.paneActivated(self)
        // A tab to the right slides in from the right, to the left — from the left (T29).
        load(push: i == from ? 0 : (i > from ? 1 : -1))
    }

    var tabURLs: [URL] { tabs.map(\.url) }

    /// Replaces this pane's tabs (a project's workspace); folders that no longer exist are skipped.
    func setTabs(_ urls: [URL]) {
        let ok = urls.filter(Self.opensAsFolder)
        guard !ok.isEmpty else { return }
        tabs = ok.map { Tab($0) }
        tabIndex = 0
        selectTab(0)
    }

    private static func same(_ a: URL, _ b: URL) -> Bool { a.std.path == b.std.path }

    func tabIndex(of url: URL) -> Int? { tabs.firstIndex { Self.same($0.url, url) } }

    /// One folder — one tab: the other tabs showing the current tab's folder close.
    func dropTwins() {
        let cur = tab
        tabs.removeAll { $0 !== cur && Self.same($0.url, cur.url) }
        tabIndex = tabs.firstIndex { $0 === cur } ?? 0
    }

    func newTab() {
        tabs.insert(Tab(tab.url), at: tabIndex + 1)
        selectTab(tabIndex + 1)
    }

    /// «Відкрити в новій вкладці» on a disk or a favourite: the tab opens next to this one and becomes current;
    /// a folder that already has a tab is just selected (one folder — one tab).
    func showInNewTab(_ url: URL) {
        if let i = tabIndex(of: url) { selectTab(i) } else {
            tabs.insert(Tab(url), at: tabIndex + 1)
            selectTab(tabIndex + 1)
        }
        focusContent()
    }

    func closeTab() {
        guard tabs.count > 1 else { return }
        tabs.remove(at: tabIndex)
        selectTab(min(tabIndex, tabs.count - 1))
    }

    // MARK: mouse (T18)

    /// The row (or tile) under a point in window coordinates.
    func entry(atWindowPoint p: NSPoint) -> Entry? {
        if tab.mode == .grid {
            guard let ip = grid.indexPathForItem(at: grid.convert(p, from: nil)), entries.indices.contains(ip.item) else { return nil }
            return entries[ip.item]
        }
        let row = table.row(at: table.convert(p, from: nil))
        return entries.indices.contains(row) ? entries[row] : nil
    }

    /// Middle button (T18): a folder opens in a new tab behind this one (as ⌘-click in Finder), a file opens.
    func openInNewTab(_ e: Entry) {
        guard e.is_dir || archive != nil || (Prefs.on(.archives) && Core.isArchive(e.path)) else {
            NSWorkspace.shared.open(e.url); return
        }
        if tabIndex(of: e.url) != nil { (NSApp.delegate as? AppDelegate)?.note("«\(e.name)» уже є серед вкладок"); return }
        tabs.insert(Tab(e.url), at: tabIndex + 1)
        rebuildTabs()
        (NSApp.delegate as? AppDelegate)?.note("«\(e.name)» — у новій вкладці")
    }

    /// Thumb wheel set to «вкладки»: one notch = the next or previous tab.
    func stepTab(_ d: Int) {
        guard tabs.count > 1 else { return }
        selectTab((tabIndex + d + tabs.count) % tabs.count)
    }

    // For the selftest: the list's columns, moving one as a drag would, a row's centre in the window.
    var tableColumnsForTest: [NSTableColumn] { table.tableColumns }
    func moveColumnForTest(_ from: Int, to: Int) { table.moveColumn(from, toColumn: to) }
    func windowPointForTest(name: String) -> NSPoint? {
        guard let i = entries.firstIndex(where: { $0.name == name }) else { return nil }
        table.layoutSubtreeIfNeeded()
        let r = table.rect(ofRow: i)
        return table.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
    }

    /// System Settings → Privacy & Security → Full Disk Access.
    @objc func openAccessSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        }
        (NSApp.delegate as? AppDelegate)?.note("Увімкни Rustlift у «Повному доступі до диска», потім перезапусти Rustlift (⌘Q і знову)")
    }

    // MARK: full path (T18)

    func showPathField() {
        host?.paneActivated(self)
        pathField.stringValue = tab.url.path
        pathField.isHidden = false
        crumbs.isHidden = true
        window?.makeFirstResponder(pathField)
        pathField.currentEditor()?.selectAll(nil)
    }

    func hidePathField() {
        pathField.isHidden = true
        crumbs.isHidden = false
        if window?.firstResponder === pathField.currentEditor() { focusContent() }
    }

    /// ↵ in the path field: a folder opens; a file opens its folder with the file selected; nonsense says so.
    private func pathEntered(_ text: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        hidePathField()
        guard !raw.isEmpty, raw != tab.url.path else { focusContent(); return }
        let cleaned = raw.replacingOccurrences(of: "file://", with: "")
        let url = URL(fileURLWithPath: ((cleaned.removingPercentEncoding ?? cleaned) as NSString).expandingTildeInPath)
        var d: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &d) {
            if d.boolValue { go(url) } else { go(url.deletingLastPathComponent()); select(paths: [url.path]) }
            focusContent()
        } else {
            host?.showError("Такого шляху нема: \(url.path)")
        }
    }

    // MARK: columns (T18)

    /// Order, widths and «shown» from the current preset; media columns only where there is audio or video.
    func applyColumns() {
        applyingColumns = true
        defer { applyingColumns = false }
        let preset = Columns.preset(for: self)
        let hasAV = Prefs.on(.media) && entries.contains(where: Media.isAV)
        for (i, c) in preset.cols.enumerated() {
            guard let from = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == c.id }) else { continue }
            if from != i, i < table.tableColumns.count { table.moveColumn(from, toColumn: i) }
            let col = table.tableColumns[i]
            col.width = CGFloat(c.width)
            var shown = c.shown || c.id == "name"
            if Columns.media.contains(c.id) {
                // ⌘3 «Медіа» shows the video columns anyway; no audio/video here = no empty columns.
                shown = (shown || (tab.mode == .media && c.id != "codec")) && hasAV
            }
            col.isHidden = !shown
        }
        fitNameColumn()
    }

    /// The pane is narrower than the columns' sum: only «Назва» gives way (never below 160 pt), so there is no
    /// sideways scrolling and «Розмір»/«Тривалість» stay in view. The preset keeps the width the user set; wider pane = it comes back.
    private func fitNameColumn() {
        guard let name = table.tableColumn(withIdentifier: .init("name")) else { return }
        let avail = tableScroll.contentSize.width
        guard avail > 300 else { return }
        let wanted = Columns.preset(for: self).cols.first { $0.id == "name" }.map { CGFloat($0.width) } ?? name.width
        let visible = table.tableColumns.filter { !$0.isHidden }
        let others = visible.filter { $0 !== name }.reduce(CGFloat(0)) { $0 + $1.width }
        let gaps = table.intercellSpacing.width * CGFloat(visible.count)
        let fit = max(160, min(wanted, avail - others - gaps - 2))
        guard abs(name.width - fit) > 0.5 else { return }
        let was = applyingColumns
        applyingColumns = true
        name.width = fit
        applyingColumns = was
    }

    override func layout() {
        super.layout()
        fitNameColumn()
        if pillWanted { placeTabPill() }
    }

    func tableViewColumnDidMove(_ n: Notification) { saveColumns() }
    func tableViewColumnDidResize(_ n: Notification) {
        saveColumns()
    }

    /// The user moved or resized a column: it goes into the current preset (both panes follow).
    private func saveColumns() {
        guard !applyingColumns, window != nil else { return }
        let now = table.tableColumns.map { ($0.identifier.rawValue, Int($0.width.rounded())) }
        Columns.store(order: now.map(\.0), widths: Dictionary(uniqueKeysWithValues: now), pane: self)
    }

    /// Double click on a header divider: the column as wide as its longest value here.
    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn column: Int) -> CGFloat {
        let col = tableView.tableColumns[column]
        var widest = (col.title as NSString).size(withAttributes: [.font: T.ui(11.5, .semibold)]).width + 18
        for row in 0..<min(entries.count, 2000) {
            if let cell = self.tableView(tableView, viewFor: col, row: row) as? FileCell {
                let w = cell.text.attributedStringValue.size().width + (col.identifier.rawValue == "name" ? 40 : 10)
                widest = max(widest, w)
            }
        }
        return ceil(min(widest, 900))
    }

    /// Right click on the header: presets, columns, save/rename/delete a preset.
    func columnsMenu() -> NSMenu {
        Columns.menu(window: window, pane: self)
    }

    // MARK: tab drag (T19)

    /// Where a tab dropped at `x` (in this pane) lands among the tabs.
    func tabInsertIndex(atX x: CGFloat) -> Int {
        let buttons = tabBar.arrangedSubviews.dropLast()   // the last one is «+»
        for (i, b) in buttons.enumerated() where x < convert(b.frame, from: tabBar).midX { return i }
        return buttons.count
    }

    /// Takes a tab out for another pane or window. The last tab stays (as a copy goes out) — a pane is never empty.
    func takeTab(at i: Int) -> Tab? {
        guard tabs.indices.contains(i) else { return nil }
        guard tabs.count > 1 else {
            let t = Tab(tabs[i].url); t.mode = tabs[i].mode; t.sortKey = tabs[i].sortKey; t.ascending = tabs[i].ascending
            return t
        }
        let t = tabs.remove(at: i)
        if tabIndex >= tabs.count || tabIndex > i { tabIndex = max(0, tabIndex - (tabIndex > i ? 1 : 0)) }
        tabIndex = min(tabIndex, tabs.count - 1)
        load()
        return t
    }

    func insertTab(_ t: Tab, at i: Int) {
        let at = min(max(i, 0), tabs.count)
        tabs.insert(t, at: at)
        selectTab(at)
    }

    /// The same pane: a tab dragged to another place among its neighbours.
    func moveTab(from i: Int, to j: Int) {
        guard tabs.indices.contains(i) else { return }
        let cur = tabs[tabIndex]
        tabs.moveItem(from: i, to: j)
        tabIndex = tabs.firstIndex { $0 === cur } ?? 0
        rebuildTabs()
    }

    /// A torn-off window starts with exactly this tab.
    func adopt(_ t: Tab) { tabs = [t]; tabIndex = 0; load() }

    // MARK: navigation

    /// Is this a folder to list? On a server nobody is asked here: the answer could keep the whole window waiting, so the
    /// listing in the background finds out. Only a path through an archive is checked, to open it as one.
    static func opensAsFolder(_ url: URL) -> Bool {
        if Servers.isRemote(url.path), !url.pathComponents.contains(where: { Core.isArchive($0) }) { return true }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// «Оновити теку»: on an FTP/SFTP server the remembered list is dropped first, so the server is asked anew.
    func refreshFolder() {
        guard let e = FTPBridge.entry(containing: tab.url.path) else { load(keepSelection: true); return }
        let path = tab.url.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            FTPBridge.forget(e, folder: path)
            usleep(1_200_000)   // macOS keeps its own copy of the list for a second (actimeo=1)
            DispatchQueue.main.async { if let self, self.tab.url.path == path { self.load(keepSelection: true) } }
        }
    }

    func go(_ url: URL, push: Int = 1) {
        let real = Self.opensAsFolder(url)
        // An archive (or a folder inside one) opens like a folder (T16).
        guard real || SmartPane.isSmart(url) || (Prefs.on(.archives) && Core.archiveSplit(url.path) != nil) else { return }
        let t = tab
        t.history = Array(t.history.prefix(t.index + 1)) + [url]
        t.index = t.history.count - 1
        dropTwins()
        load(push: push)
    }

    func back() { if tab.index > 0 { tab.index -= 1; load(push: -1) } }
    func forward() { if tab.index < tab.history.count - 1 { tab.index += 1; load(push: 1) } }

    func up() {
        let cur = tab.url.std
        guard cur.path != "/", !SmartPane.isSmart(cur) else { return }
        let parent = cur.deletingLastPathComponent()
        go(parent, push: -1)
        select(paths: [cur.path])
    }

    func setMode(_ m: ViewMode) { tab.mode = m; load(keepSelection: true) }

    /// Double click: an archive is extracted next to itself (T16); everything else opens as with Return.
    @objc func doubleClicked() {
        let sel = selectedEntries()
        if archive == nil, Prefs.on(.archives), sel.count == 1, !sel[0].is_dir, Core.isArchive(sel[0].path) {
            Archive.extract(ArcExtract(archive: sel[0].path))
            return
        }
        openSelection()
    }

    /// Return / ⌘↓: folders and archives open in the pane; files open in their program.
    @objc func openSelection() {
        let sel = selectedEntries()
        guard !sel.isEmpty else { return }
        if let a = archive {
            for e in sel {
                if e.is_dir { go(e.url); return }
                Archive.open(e, in: a.archive)
            }
            return
        }
        if Prefs.on(.archives), sel.count == 1, !sel[0].is_dir, Core.isArchive(sel[0].path) {
            go(sel[0].url)
            return
        }
        if sel.count == 1, sel[0].is_dir {
            if isBundle(sel[0]) { NSWorkspace.shared.open(sel[0].url) } else { go(sel[0].url) }
            return
        }
        for e in sel {
            if e.is_dir && !isBundle(e) { go(e.url) } else { NSWorkspace.shared.open(e.url) }
        }
    }

    /// A package (app, library, project) shows as one item and opens as a whole, as in Finder. The core gives folders no
    /// extension, so it is read from the name here; no disk access, so a silent server cannot hold the main thread.
    static let packageExts: Set<String> = ["app", "bundle", "framework", "plugin", "kext", "prefpane", "appex", "xpc",
        "fcpbundle", "photoslibrary", "logicx", "musiclibrary", "tvlibrary", "imovielibrary", "band", "drp", "rtfd", "pages", "numbers", "key"]
    private func isBundle(_ e: Entry) -> Bool {
        e.is_dir && !e.is_link && Pane.packageExts.contains((e.name as NSString).pathExtension.lowercased())
    }

    // MARK: loading

    /// How long a folder may take before grey rows show (T29); `RUSTLIFT_SLOW_LIST_MS` makes folders slow for tests and demos.
    static let skeletonDelay = 0.15
    private static var slowMillis: UInt32 { getenv("RUSTLIFT_SLOW_LIST_MS").flatMap { UInt32(String(cString: $0)) } ?? 0 }
    var skeletonShown: Bool { !skeleton.isHidden }

    private final class ListWait {
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: Result<[Entry], Error>?
        var abandoned = false
    }

    /// Reads a folder in the background. A fast one (the usual case) is waited for here, so everything behaves as before;
    /// a slow one (a network disk) answers nil after 150 ms and delivers through `late` on the main thread.
    private func listBudgeted(_ path: String, hidden: Bool, late: @escaping (Result<[Entry], Error>) -> Void) -> Result<[Entry], Error>? {
        let w = ListWait()
        let slow = Self.slowMillis
        let more = Trash.merged(into: URL(fileURLWithPath: path, isDirectory: true))
        DispatchQueue.global(qos: .userInteractive).async {
            if slow > 0 { usleep(slow * 1000) }
            let r = Result { () -> [Entry] in
                let own = try Core.list(path, hidden: hidden).entries
                guard !more.isEmpty else { return own }
                // A disk's trash that cannot be read is left out, the rest still shows.
                let all = own + more.flatMap { (try? Core.list($0, hidden: hidden).entries) ?? [] }
                return all.sorted { a, b in a.is_dir != b.is_dir ? a.is_dir : a.name.localizedStandardCompare(b.name) == .orderedAscending }
            }
            w.lock.lock()
            if w.abandoned { w.lock.unlock(); DispatchQueue.main.async { late(r) }; return }
            w.result = r
            w.lock.unlock()
            w.sem.signal()
        }
        if w.sem.wait(timeout: .now() + Self.skeletonDelay) == .success { return w.result }
        w.lock.lock()
        defer { w.lock.unlock() }
        if let r = w.result { return r }   // finished in the gap
        w.abandoned = true
        return nil
    }

    func load(keepSelection: Bool = false, push: Int = 0) {
        let previous = keepSelection ? Set(selectedEntries().map(\.path)) : []
        let real = Self.opensAsFolder(tab.url)
        remote = Servers.isRemote(tab.url.path)
        archive = real || SmartPane.isSmart(tab.url) || !Prefs.on(.archives) ? nil : Core.archiveSplit(tab.url.path)
        loadGen += 1
        let gen = loadGen
        pendingSelect = nil
        hideSkeleton()
        if SmartPane.isSmart(tab.url) {
            let folder = SmartPane.folder(tab.url)
            let result = Result { try folder.map(SmartPane.entries) ?? [] }
            finishLoad(result, previous: previous, keepSelection: keepSelection, push: push, real: false)
        } else if archive == nil {
            let result = listBudgeted(tab.url.path, hidden: showHidden) { [weak self] r in
                guard let self, gen == self.loadGen else { return }
                self.finishLoad(r, previous: previous, keepSelection: keepSelection, push: push, real: real)
            }
            if let result {
                finishLoad(result, previous: previous, keepSelection: keepSelection, push: push, real: real)
            } else {
                // Slow folder: the tabs and the path are already the new ones, the list shows grey rows until it arrives.
                entries = []
                emptyLabel.stringValue = ""
                accessButton.isHidden = true
                table.reloadData(); grid.reloadData()
                watcher?.cancel(); watcher = nil   // the folder left behind must not restart this load
                rebuildTabs(); rebuildCrumbs()
                showSkeleton()
                host?.paneChanged(self)
                if remote {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.silentServer) { [weak self] in
                        guard let self, gen == self.loadGen, self.skeletonShown else { return }
                        self.hideSkeleton()
                        // The listing goes on: if the server wakes up, the folder still appears.
                        self.serverTrouble("Сервер довго не відповідає")
                        self.host?.paneChanged(self)
                    }
                }
            }
        } else {
            let result = Result { try Core.archiveDir(tab.url.path, password: Archive.passwords[archive!.archive], hidden: showHidden).entries }
            finishLoad(result, previous: previous, keepSelection: keepSelection, push: push, real: real)
        }
    }

    /// For the checks: what the empty pane says.
    var emptyText: String { emptyLabel.stringValue }

    /// Words in the empty pane, and for an FTP/SFTP server the button that connects anew.
    private func serverTrouble(_ text: String) {
        emptyLabel.stringValue = text
        accessButton.title = "Підключитися знову"
        accessButton.toolTip = "Закрити зависле з'єднання й відкрити цю теку через нове"
        accessButton.action = #selector(reconnectServer)
        accessButton.isHidden = FTPBridge.entry(containing: tab.url.path) == nil
    }

    @objc private func reconnectServer() { (NSApp.delegate as? AppDelegate)?.reconnect(self) }

    private func showSkeleton() {
        // The column header stays where it is: the list does not jump down when the rows arrive.
        skeletonTop?.constant = tab.mode == .grid ? 0 : (table.headerView?.frame.height ?? 26)
        skeleton.isHidden = false
        skeleton.start()
    }

    private func hideSkeleton() {
        guard !skeleton.isHidden else { return }
        skeleton.stop()
        skeleton.isHidden = true
    }

    private func finishLoad(_ result: Result<[Entry], Error>, previous: Set<String>, keepSelection: Bool, push: Int, real: Bool) {
        hideSkeleton()
        loading = true
        defer { loading = false }
        switch result {
        case .success(let list):
            entries = list
            emptyLabel.stringValue = entries.isEmpty ? "Порожньо" : ""
            accessButton.isHidden = true
            askedPassword = false
        case .failure(let error):
            entries = []
            let msg = error.localizedDescription
            if let a = archive, msg == Archive.needPassword || msg == Archive.wrongPassword {
                emptyLabel.stringValue = "Архів під паролем"
                if !askedPassword || msg == Archive.wrongPassword, let w = window {
                    askedPassword = true
                    Archive.askPassword(for: a.archive, wrong: msg == Archive.wrongPassword, in: w) { [weak self] pw in
                        Archive.passwords[a.archive] = pw
                        self?.load()
                    }
                }
            } else if remote, archive == nil {
                serverTrouble("Сервер не віддав теку: \(msg)")
            } else {
                accessButton.title = "Відкрити налаштування доступу"
                accessButton.toolTip = Self.accessTip
                accessButton.action = #selector(openAccessSettings)
                emptyLabel.stringValue = archive != nil ? "Не вдалося відкрити архів: \(msg)"
                    : (Trash.isTrash(tab.url) ? Trash.noAccess : "Немає доступу: \(msg)")
                // No access → the button that opens exactly the right page of System Settings.
                accessButton.isHidden = archive != nil
            }
        }
        maxFile = entries.filter { !$0.is_dir }.map(\.size).max() ?? 0
        if archive == nil, real, tab.url.path != lastVisit {
            lastVisit = tab.url.path
            Nav.visit(tab.url)
        }
        if !keepSelection { media = media.filter { k, _ in entries.contains { $0.path == k } } }
        sortEntries()
        if tab.mode == .media && !Prefs.on(.media) { tab.mode = .list }
        applyColumns()
        table.rowHeight = T.row(tab.mode == .media ? 46 : 28)
        tableScroll.isHidden = tab.mode == .grid
        gridScroll.isHidden = tab.mode != .grid
        startProbing()
        table.sortDescriptors = [NSSortDescriptor(key: tab.sortKey, ascending: tab.ascending)]
        table.headerView?.needsDisplay = true
        table.reloadData()
        grid.reloadData()
        if !previous.isEmpty { select(paths: previous) }
        if let wanted = pendingSelect { pendingSelect = nil; select(paths: wanted) }
        syncGlide(animated: false)
        rebuildTabs()
        rebuildCrumbs()
        watch()
        host?.paneChanged(self)
        // T29: entering a folder or going back slides the content in from that side (a reload does nothing).
        if push != 0, window != nil { Motion.slideIn(tab.mode == .grid ? gridScroll : tableScroll, dx: CGFloat(push) * 24) }
    }

    /// Reads media info in the background, in small batches, so the list never stalls.
    private func startProbing() {
        probeGeneration += 1
        let gen = probeGeneration
        let todo = archive != nil || remote || !Prefs.on(.media) ? [] : entries.filter { Media.probeable($0) && media[$0.path] == nil }.map(\.path)
        guard !todo.isEmpty else { return }
        let batches = stride(from: 0, to: todo.count, by: 12).map { Array(todo[$0..<min($0 + 12, todo.count)]) }
        for batch in batches {
            Self.probeQueue.async { [weak self] in
                guard let self, gen == self.currentGeneration() else { return }
                let infos = (try? Core.probe(batch)) ?? []
                DispatchQueue.main.async {
                    guard gen == self.probeGeneration else { return }
                    for m in infos { self.media[m.path] = m }
                    self.refreshMediaCells()
                }
            }
        }
    }

    private func currentGeneration() -> Int { DispatchQueue.main.sync { probeGeneration } }

    private func refreshMediaCells() {
        let cols = IndexSet(Self.mediaColumns.compactMap { id in
            let i = table.column(withIdentifier: .init(id)); return i >= 0 ? i : nil
        } + [table.column(withIdentifier: .init("name"))].filter { $0 >= 0 })
        table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<entries.count), columnIndexes: cols)
        for case let item as GridItem in grid.visibleItems() {
            if let m = media[item.path] { item.setDuration(m) }
        }
        if ["dur", "res", "fps", "codec"].contains(tab.sortKey) { resort() }
        host?.paneChanged(self)
    }

    private func resort() {
        let keep = Set(selectedEntries().map(\.path))
        sortEntries()
        table.reloadData()
        grid.reloadData()
        select(paths: keep)
    }

    /// `fresh`: the entries come straight from the core (already by name).
    private func sortEntries(fresh: Bool = true) {
        let key = tab.sortKey, asc = tab.ascending
        guard key != "name" || !asc || !fresh else { return } // the core already returns folders first, natural order
        // By date: folders and files in one timeline (folders on top would break the order).
        let foldersFirst = key != "mtime"
        entries.sort { a, b in
            if foldersFirst, a.is_dir != b.is_dir { return a.is_dir }
            let r: ComparisonResult
            switch key {
            case "size": r = a.size == b.size ? .orderedSame : (a.size < b.size ? .orderedAscending : .orderedDescending)
            case "mtime": r = a.mtime == b.mtime ? .orderedSame : (a.mtime < b.mtime ? .orderedAscending : .orderedDescending)
            case "kind": r = a.ext.compare(b.ext)
            case "dur", "res", "fps", "codec":
                let (ma, mb) = (media[a.path], media[b.path])
                let va: Double, vb: Double
                switch key {
                case "dur": (va, vb) = (ma?.duration ?? -1, mb?.duration ?? -1)
                case "res": (va, vb) = (Double((ma?.width ?? 0) * (ma?.height ?? 0)), Double((mb?.width ?? 0) * (mb?.height ?? 0)))
                case "fps": (va, vb) = (ma?.fps ?? -1, mb?.fps ?? -1)
                default:
                    let c = (ma?.codec ?? "~").compare(mb?.codec ?? "~")
                    (va, vb) = (c == .orderedAscending ? 0 : 1, c == .orderedDescending ? 0 : 1)
                }
                r = va == vb ? .orderedSame : (va < vb ? .orderedAscending : .orderedDescending)
            default: r = a.name.localizedStandardCompare(b.name)
            }
            let ordered = r == .orderedSame ? a.name.localizedStandardCompare(b.name) : r
            return asc ? ordered == .orderedAscending : ordered == .orderedDescending
        }
    }

    private func watch() {
        watcher?.cancel()
        watcher = nil
        // Inside an archive: watch the archive file's folder, so a changed archive reloads.
        let watched = archive.map { ($0.archive as NSString).deletingLastPathComponent } ?? tab.url.path
        guard remote else { startWatching(open(watched, O_EVTONLY)); return }
        // A server may keep even `open` waiting: not on the main thread.
        let gen = loadGen
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fd = open(watched, O_EVTONLY)
            DispatchQueue.main.async {
                guard let self, gen == self.loadGen else { if fd >= 0 { DispatchQueue.global(qos: .utility).async { close(fd) } }; return }
                self.startWatching(fd)
            }
        }
    }

    private func startWatching(_ fd: Int32) {
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            // Let bursts of changes settle before reloading.
            NSObject.cancelPreviousPerformRequests(withTarget: self as Any, selector: #selector(Pane.reloadSoon), object: nil)
            self?.perform(#selector(Pane.reloadSoon), with: nil, afterDelay: 0.15)
        }
        src.setCancelHandler { DispatchQueue.global(qos: .utility).async { close(fd) } }
        src.resume()
        watcher = src
    }

    @objc private func reloadSoon() { load(keepSelection: true) }

    // MARK: selection

    func selectedEntries() -> [Entry] {
        if tab.mode == .list {
            return table.selectedRowIndexes.compactMap { entries.indices.contains($0) ? entries[$0] : nil }
        }
        return grid.selectionIndexPaths.compactMap { entries.indices.contains($0.item) ? entries[$0.item] : nil }
    }

    func select(paths: Set<String>) {
        // The folder is still loading (grey rows): the wish waits for the list.
        if !skeleton.isHidden { pendingSelect = paths; return }
        let idx = IndexSet(entries.indices.filter { paths.contains(entries[$0].path) || paths.contains(entries[$0].url.std.path) })
        table.selectRowIndexes(idx, byExtendingSelection: false)
        grid.selectionIndexPaths = Set(idx.map { IndexPath(item: $0, section: 0) })
        if let first = idx.first {
            table.scrollRowToVisible(first)
            grid.scrollToItems(at: [IndexPath(item: first, section: 0)], scrollPosition: .nearestHorizontalEdge)
        }
    }

    func focusContent() { window?.makeFirstResponder(tab.mode == .list ? table : grid) }

    func selectAll() { table.selectAll(nil); grid.selectAll(nil) }

    /// What Quick Look shows: the files, or inside an archive their copies in a temporary folder (T16).
    func previewURLs() -> [URL] {
        let sel = selectedEntries()
        guard let a = archive else { return sel.map(\.url) }
        return sel.filter { !$0.is_dir }.compactMap { Archive.peek($0, in: a.archive) }
    }

    /// An arrow key from the Quick Look panel: the list (up/down) or the grid (all four) moves its selection.
    func quickLookStep(_ e: NSEvent) -> Bool {
        if tab.mode == .grid { grid.keyDown(with: e); return true }
        guard e.keyCode == 125 || e.keyCode == 126 else { return false }
        table.keyDown(with: e)
        return true
    }

    // MARK: keys (shared by list and grid)

    func handleKey(_ e: NSEvent) -> Bool {
        let cmd = e.modifierFlags.contains(.command)
        switch e.keyCode {
        case 48: host?.tabToOther(from: self); return true                    // Tab
        case 36, 76: openSelection(); return true                              // Return
        case 49: host?.toggleQuickLook(); return true                          // Space
        case 96: transferToOther(.copy); return true                           // F5
        case 97 where archive != nil, 120 where archive != nil: host?.showError(Archive.readOnly); return true
        case 97: transferToOther(.move); return true                           // F6
        case 120: renameSelection(); return true                               // F2
        case 125 where cmd: openSelection(); return true                       // Cmd-Down
        case 126 where cmd: up(); return true                                  // Cmd-Up
        case 51 where !cmd: up(); return true                                  // Backspace
        default: return false
        }
    }

    func activate() {
        host?.paneActivated(self)
        focusContent()
        if selectedEntries().isEmpty, !entries.isEmpty { select(paths: [entries[0].path]) }
    }

    func transferToOther(_ kind: Core.Kind) {
        let sel = selectedEntries()
        guard !sel.isEmpty, let other = host?.otherPane(of: self) else { return }
        if let a = archive {
            // F5 inside an archive takes the selection out into the other pane.
            guard other.archive == nil else { NSSound.beep(); return }
            Archive.extract(ArcExtract(archive: a.archive, items: sel.map { Archive.innerPath($0.path, of: a.archive) }, dest: other.tab.url.path))
            return
        }
        if other.archive != nil { host?.showError(Archive.readOnly); return }
        host?.transfer(sel.map(\.url), to: other.tab.url, kind: kind)
    }

    func renameSelection() {
        if archive != nil { host?.showError(Archive.readOnly); return }
        guard let e = selectedEntries().first, let window else { return }
        askName(title: "Перейменувати", initial: e.name, in: window) { [weak self] newName in
            guard newName != e.name else { return }
            do {
                let dest = try Core.rename(e.path, newName)
                (NSApp.delegate as? AppDelegate)?.recordRename(from: e.path, to: dest)
                self?.load()
                self?.select(paths: [dest])
            } catch { self?.host?.showError(error.localizedDescription) }
        }
    }

    func newFolder() {
        if archive != nil { host?.showError(Archive.readOnly); return }
        if SmartPane.isSmart(tab.url) { host?.showError(SmartPane.readOnly); return }
        do {
            let p = try Core.mkdir(tab.url.path, "Нова тека")
            (NSApp.delegate as? AppDelegate)?.recordMkdir(p)
            load()
            select(paths: [p])
            renameSelection()
        } catch { host?.showError(error.localizedDescription) }
    }

    /// T30: ask a name, make the folder here and move the selection into it.
    func newFolderWithSelection() {
        if SmartPane.isSmart(tab.url) { host?.showError(SmartPane.readOnly); return }
        if archive != nil { host?.showError(Archive.readOnly); return }
        let urls = selectedEntries().map(\.url)
        guard !urls.isEmpty, let window else { NSSound.beep(); return }
        let parent = tab.url
        askName(title: Gather.title(urls.count), initial: "Нова тека", in: window) { name in
            (NSApp.delegate as? AppDelegate)?.gather(urls, in: parent, name: name)
        }
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard let col, entries.indices.contains(row) else { return nil }
        let e = entries[row]
        let id = col.identifier
        let big = tab.mode == .media
        let cellId = NSUserInterfaceItemIdentifier(id.rawValue == "name" && big ? "nameMedia" : id.rawValue)
        let cell = (tableView.makeView(withIdentifier: cellId, owner: self) as? FileCell) ?? FileCell(id: cellId)
        let m = media[e.path]
        cell.toolTip = nil
        switch id.rawValue {
        case "name":
            cell.text.stringValue = e.name
            cell.text.font = T.ui(13)
            cell.text.textColor = e.hidden ? T.muted : T.fg
            let icon = archive != nil || remote ? Archive.icon(for: e) : NSWorkspace.shared.icon(forFile: e.path)
            if let thumb = cell.thumb {
                thumb.fallback = icon
                thumb.duration = m?.duration ?? 0
                thumb.isVideo = Media.video.contains(e.ext) && m?.kind == "video"
                thumb.path = e.path
            } else {
                cell.icon?.image = icon
            }
        case "dur":
            cell.text.stringValue = m.flatMap { $0.kind == "image" ? nil : Media.duration($0.duration) } ?? ""
            cell.text.alignment = .right
        case "res":
            cell.text.stringValue = m.map(Media.frame) ?? ""
        case "fps":
            cell.text.stringValue = m.map(Media.fps) ?? ""
            cell.toolTip = m.map(Media.details)
        case "codec":
            cell.text.stringValue = m.map { $0.error == nil ? Media.codec($0) : "—" } ?? ""
            cell.toolTip = m.map(Media.details)
        case "size":
            if let f = Convert.live[e.path] {
                cell.text.stringValue = "⟳ \(Int((f * 100).rounded())) %"
                cell.text.textColor = T.accent
                cell.toolTip = "Перетворюється"
                cell.setShare(nil)
            } else {
                cell.text.stringValue = e.is_dir ? "—" : T.size(e.size)
                cell.text.textColor = T.fg2
                cell.setShare(Self.share(of: e, max: maxFile))
            }
            cell.text.alignment = .right
        case "mtime":
            cell.text.attributedStringValue = T.whenColumn(Int64(e.mtime), font: cell.text.font ?? T.digits(11.5))
        default:
            // Тип — тихіше за дату й розмір: це підказка, а не дані.
            cell.text.stringValue = e.is_dir ? (isBundle(e) ? "програма" : "тека") : e.ext.uppercased()
            cell.dim = true
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FileRow() }

    /// Shares below this draw nothing: a bar of 2–3 points reads as a speck of dirt, not as a gauge.
    static let smallestShare = 0.07

    /// The share of the biggest file in the folder (0…1); nil for folders, files under 7 % of it and when the bar is off (T29).
    static func share(of e: Entry, max: UInt64) -> Double? {
        guard Prefs.s.look.size_bar, !e.is_dir, max > 0 else { return nil }
        let f = min(1, Double(e.size) / Double(max))
        return f < smallestShare ? nil : f
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard let d = tableView.sortDescriptors.first, let key = d.key else { return }
        tab.sortKey = key
        tab.ascending = d.ascending
        let keep = Set(selectedEntries().map(\.path))
        // A server is not asked again just to change the order.
        let fresh = remote ? nil : try? Core.list(tab.url.path, hidden: showHidden).entries
        entries = fresh ?? entries
        sortEntries(fresh: fresh != nil)
        grid.reloadData()
        tableView.reloadData()
        tableView.headerView?.needsDisplay = true
        select(paths: keep)
    }

    /// Sort by a column from code (the palette's «Великі файли тут»): fresh list, folders first, selection kept.
    func sortBy(_ key: String, ascending: Bool) {
        tab.sortKey = key
        tab.ascending = ascending
        let keep = Set(selectedEntries().map(\.path))
        // A server is not asked again just to change the order.
        let fresh = remote ? nil : try? Core.list(tab.url.path, hidden: showHidden).entries
        entries = fresh ?? entries
        sortEntries(fresh: fresh != nil)
        table.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        grid.reloadData()
        table.headerView?.needsDisplay = true
        table.reloadData()
        select(paths: keep)
    }

    func tableViewSelectionDidChange(_ n: Notification) {
        syncGlide(animated: !loading)
        host?.paneChanged(self)
    }

    // MARK: the gliding selection (T29)

    /// One bar under the rows follows the selection. A solid run of rows is a bar that stretches from row to row;
    /// a torn selection (⌘-click) is painted row by row as before. A reload or a new folder just places it.
    private func syncGlide(animated: Bool) {
        let idx = table.selectedRowIndexes
        guard let first = idx.first, let last = idx.last, last - first + 1 == idx.count else {
            glide.hide()
            setGlideOn(idx.isEmpty)
            return
        }
        setGlideOn(true)
        let top = table.rect(ofRow: first), bottom = table.rect(ofRow: last)
        glide.color = T.sel
        glide.cross = (0, max(table.bounds.width, 1))
        glide.move(top.minY, bottom.maxY, animated: animated && table.window != nil)
    }

    private func setGlideOn(_ on: Bool) {
        guard table.glideOn != on else { return }
        table.glideOn = on
        table.enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
    }

    /// Files that just arrived (copied, moved, dropped here): their rows settle with a small overshoot and flash amber.
    /// A moment later: right after the job the folder watcher reloads the list once more (0.15 s), which would throw
    /// the moving rows away, and fresh rows do not exist before a layout.
    func land(_ paths: Set<String>) {
        guard Motion.on else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.landNow(paths) }
    }

    /// The rows that landed (the selftest reads the count).
    @discardableResult
    func landNow(_ paths: Set<String>) -> Int {
        guard tab.mode != .grid, skeleton.isHidden else { return 0 }
        table.layoutSubtreeIfNeeded()
        var n = 0
        for (i, e) in entries.enumerated() where paths.contains(e.path) {
            if let row = table.rowView(atRow: i, makeIfNecessary: false) { Motion.land(row, flash: T.accent); n += 1 }
            if n >= 12 { break }
        }
        return n
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor col: NSTableColumn?, row: Int) -> String? {
        col?.identifier.rawValue == "name" ? entries[row].name : nil
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        entries.indices.contains(row) ? writer(entries[row]) : nil
    }

    /// What a dragged row carries: the file itself, or inside an archive a promise that extracts it (T16).
    private func writer(_ e: Entry) -> NSPasteboardWriting {
        if let a = archive { return ArchiveDrag(archive: a.archive, entry: e, delegate: ArchivePromises.shared) }
        return e.url as NSURL
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        let target = dropTarget(row: op == .on ? row : nil)
        if target == nil { tableView.setDropRow(-1, dropOperation: .on) }
        return dragOperation(info, to: target ?? tab.url)
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
        accept(info, to: dropTarget(row: op == .on ? row : nil) ?? tab.url)
    }

    // MARK: grid

    func collectionView(_ cv: NSCollectionView, numberOfItemsInSection section: Int) -> Int { entries.count }

    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        let item = cv.makeItem(withIdentifier: GridItem.id, for: ip) as! GridItem
        let e = entries[ip.item]
        item.name.stringValue = e.name
        item.path = e.path
        item.thumb.fallback = archive != nil || remote ? Archive.icon(for: e) : NSWorkspace.shared.icon(forFile: e.path)
        item.setDuration(media[e.path])
        item.thumb.path = e.is_dir || archive != nil ? "" : e.path
        if e.is_dir { item.thumb.needsDisplay = true }
        return item
    }

    func collectionView(_ cv: NSCollectionView, didSelectItemsAt ips: Set<IndexPath>) { host?.paneChanged(self) }
    func collectionView(_ cv: NSCollectionView, didDeselectItemsAt ips: Set<IndexPath>) { host?.paneChanged(self) }

    func collectionView(_ cv: NSCollectionView, pasteboardWriterForItemAt ip: IndexPath) -> NSPasteboardWriting? {
        writer(entries[ip.item])
    }

    func collectionView(_ cv: NSCollectionView, validateDrop info: NSDraggingInfo, proposedIndexPath ip: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation op: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let target = op.pointee == .on ? dropTarget(row: ip.pointee.item) : nil
        if target == nil { op.pointee = .before }
        return dragOperation(info, to: target ?? tab.url)
    }

    func collectionView(_ cv: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath ip: IndexPath,
                        dropOperation op: NSCollectionView.DropOperation) -> Bool {
        accept(info, to: (op == .on ? dropTarget(row: ip.item) : nil) ?? tab.url)
    }

    // MARK: drag and drop

    private func dropTarget(row: Int?) -> URL? {
        guard let row, entries.indices.contains(row), entries[row].is_dir, !isBundle(entries[row]) else { return nil }
        return entries[row].url
    }

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    private func dragOperation(_ info: NSDraggingInfo, to dir: URL) -> NSDragOperation {
        if archive != nil || SmartPane.isSmart(dir) { return [] }
        let promised = ArchiveDrag.read(info.draggingPasteboard)
        if !promised.isEmpty { return promised.contains { $0.archive == dir.path || dir.path.hasPrefix($0.archive + "/") } ? [] : .copy }
        let us = urls(info)
        guard !us.isEmpty else { return [] }
        let d = dir.std
        if us.allSatisfy({ $0.deletingLastPathComponent().std == d || $0.std == d }) { return [] }
        if NSEvent.modifierFlags.contains(.option) { return .copy }
        return sameVolume(us[0], dir) ? .move : .copy
    }

    private func accept(_ info: NSDraggingInfo, to dir: URL) -> Bool {
        let op = dragOperation(info, to: dir)
        guard !op.isEmpty else { return false }
        let promised = ArchiveDrag.read(info.draggingPasteboard)
        if let first = promised.first {
            // Dragged out of an archive in our other pane: an ordinary extraction job into this folder.
            Archive.extract(ArcExtract(archive: first.archive, items: promised.filter { $0.archive == first.archive }.map(\.inner), dest: dir.path))
            return true
        }
        host?.transfer(urls(info), to: dir, kind: op == .move ? .move : .copy)
        return true
    }

    private func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let va = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        let vb = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        return va != nil && va == vb
    }

    /// Redraws the rows of these files (conversion progress in the size column, T14).
    func showLive(_ paths: Set<String>) {
        guard let col = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "size" }) else { return }
        let rows = IndexSet(entries.indices.filter { paths.contains(entries[$0].path) })
        if !rows.isEmpty { table.reloadData(forRowIndexes: rows, columnIndexes: [col]) }
    }

    // MARK: context menu

    func contextMenu() -> NSMenu {
        let m = NSMenu()
        func add(_ t: String, _ k: String = "", _ a: @escaping () -> Void) {
            let i = ClosureItem(title: t, key: k, action: a); m.addItem(i)
        }
        if archive != nil {
            add("Відкрити") { [weak self] in self?.openSelection() }
            add("Швидкий перегляд (Space)") { [weak self] in self?.host?.toggleQuickLook() }
            m.addItem(.separator())
            Archive.menuItems(for: selectedEntries().map(\.url), in: self).forEach(m.addItem)
            return m
        }
        // Order and «show» from the settings (T15); a new group starts after a separator.
        let urls = selectedEntries().map(\.url)
        if Trash.isTrash(tab.url) { Trash.menuItems(for: urls, in: self).forEach(m.addItem); return m }
        var lastGroup: Int?
        let byID = Dictionary(uniqueKeysWithValues: Actions.context.map { ($0.id, $0) })
        let order = Prefs.s.context.isEmpty ? Prefs.defaults.context : Prefs.s.context
        for entry in order where entry.shown {
            guard let c = byID[entry.id], Prefs.on(c.feature) else { continue }
            let items = contextItems(c.id, urls)
            guard !items.isEmpty else { continue }
            items.forEach { CtxIcons.apply($0, id: c.id) }
            if let g = lastGroup, g != c.group, m.items.last?.isSeparatorItem == false { m.addItem(.separator()) }
            lastGroup = c.group
            items.forEach(m.addItem)
        }
        return m
    }

    /// Right click on empty space: the folder itself (T22.1) — new folder, paste, view, sort, where it is.
    func folderMenu() -> NSMenu {
        let m = NSMenu()
        let app = NSApp.delegate as? AppDelegate
        let here = tab.url
        func add(_ t: String, _ icon: String, key: String = "", _ run: @escaping () -> Void) -> NSMenuItem {
            let i = keyedItem(t, key, action: run)
            i.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            m.addItem(i)
            return i
        }
        let ro = archive != nil
        add("Нова тека", "folder.badge.plus", key: "⌘⇧N") { [weak self] in self?.newFolder() }.isEnabled = !ro
        let canPaste = (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.isEmpty == false
        add("Вставити", "doc.on.clipboard", key: "⌘V") { app?.pasteCommand() }.isEnabled = (canPaste || PasteText.clipboard() != nil) && !ro
        add("Перемістити сюди", "folder", key: "⌘⌥V") { app?.pasteCommand(move: true) }.isEnabled = canPaste && !ro
        add("Виділити все", "checklist", key: "⌘A") { [weak self] in self?.selectAll() }
        m.addItem(.separator())
        add("Інформація про теку", "info.circle", key: "⌘I") { [weak self] in self?.showInfo() }.isEnabled = !ro
        add("Копіювати шлях теки", "link") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(here.path, forType: .string)
            app?.note("Скопійовано: \(here.path)")
        }
        add("Відкрити теку у Finder", "macwindow") {
            if let f = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
                NSWorkspace.shared.open([here], withApplicationAt: f, configuration: NSWorkspace.OpenConfiguration())
            }
        }.isEnabled = !ro
        add("Відкрити в Терміналі", "terminal") {
            if let t = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                NSWorkspace.shared.open([here], withApplicationAt: t, configuration: NSWorkspace.OpenConfiguration())
            }
        }.isEnabled = !ro
        add("Додати теку в бічне меню", "sidebar.left") {
            guard let app else { return }
            let n = app.library.add(folders: [here.path], to: "favorites")
            app.note(n > 0 ? "У бічному меню: «\(here.lastPathComponent)»" : "Ця тека вже в бічному меню")
        }.isEnabled = !ro
        m.addItem(.separator())
        let view = NSMenu()
        for (t, mode, on) in [("Список", ViewMode.list, true), ("Медіа", ViewMode.media, Prefs.on(.media)), ("Плитка", ViewMode.grid, true)] where on {
            let i = ClosureItem(title: t, key: "") { app?.setMode(mode) }
            i.state = tab.mode == mode ? .on : .off
            view.addItem(i)
        }
        let vi = NSMenuItem(title: "Вид", action: nil, keyEquivalent: ""); vi.submenu = view
        vi.image = NSImage(systemSymbolName: "rectangle.grid.1x2", accessibilityDescription: nil)
        m.addItem(vi)
        let sort = NSMenu()
        for (t, k) in [("Назвою", "name"), ("Датою зміни", "mtime"), ("Розміром", "size"), ("Типом", "kind")] {
            let i = ClosureItem(title: t, key: "") { [weak self] in
                guard let self else { return }
                self.sortBy(k, ascending: self.tab.sortKey == k ? !self.tab.ascending : k == "name" || k == "kind")
            }
            i.state = tab.sortKey == k ? .on : .off
            sort.addItem(i)
        }
        let si = NSMenuItem(title: "Сортувати за", action: nil, keyEquivalent: ""); si.submenu = sort
        si.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: nil)
        m.addItem(si)
        let ci = NSMenuItem(title: "Колонки", action: nil, keyEquivalent: ""); ci.submenu = columnsMenu()
        ci.image = NSImage(systemSymbolName: "tablecells", accessibilityDescription: nil)
        m.addItem(ci)
        let hid = add(showHidden ? "Сховати приховані" : "Показати приховані", "eye", key: "⌘⇧.") { [weak self] in
            guard let self else { return }
            self.showHidden.toggle(); self.load(keepSelection: true)
        }
        hid.state = showHidden ? .on : .off
        return m
    }

    /// ⌘I: the selection, or the open folder when nothing is selected.
    func showInfo() {
        guard archive == nil else { NSSound.beep(); return }
        let urls = selectedEntries().map { URL(fileURLWithPath: $0.path, isDirectory: $0.is_dir) }
        InfoController.show(urls.isEmpty ? [URL(fileURLWithPath: tab.url.path, isDirectory: true)] : urls, over: window)
    }

    /// The menu items behind one right-click entry.
    private func contextItems(_ id: String, _ urls: [URL]) -> [NSMenuItem] {
        let app = NSApp.delegate as? AppDelegate
        func one(_ t: String, _ a: @escaping () -> Void) -> [NSMenuItem] { [ClosureItem(title: t, key: "", action: a)] }
        switch id {
        case "open":
            var items = one("Відкрити") { [weak self] in self?.openSelection() }
            let sel = selectedEntries()
            if sel.count == 1, isBundle(sel[0]), archive == nil {
                let e = sel[0]
                items += one("Показати вміст пакета") { [weak self] in self?.go(e.url) }
            }
            return items
        case "finder": return one("Показати у Finder") { DefaultViewer.revealInFinder(urls) }
        case "send": return Send.menuItem(for: urls, window: window).map { [$0] } ?? []
        case "addSidebar":
            let dirs = selectedEntries().filter(\.is_dir).map(\.path)
            guard !dirs.isEmpty, archive == nil else { return [] }
            return one(dirs.count == 1 ? "Додати в бічне меню" : "Додати в бічне меню (\(dirs.count))") {
                guard let app else { return }
                let n = app.library.add(folders: dirs, to: "favorites")
                app.note(n > 0 ? "У бічному меню, «Улюблені»: +\(n). Тека на диску не змінилась" : "Ця тека вже в бічному меню")
            }
        case "info": return [keyedItem("Інформація", "⌘I") { [weak self] in self?.showInfo() }]
        case "copyPath": return one("Копіювати шлях") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
        }
        case "newFolderWith":
            guard !urls.isEmpty, archive == nil else { return [] }
            return [keyedItem(Gather.title(urls.count), "⌃⌘N") { [weak self] in self?.newFolderWithSelection() }]
        case "copyOther": return [keyedItem("Копіювати в іншу панель", "⌘⇧C", tip: "Або F5") { [weak self] in self?.transferToOther(.copy) }]
        case "moveOther": return [keyedItem("Перенести в іншу панель", "⌘⇧X", tip: "Або F6") { [weak self] in self?.transferToOther(.move) }]
        case "rename": return [keyedItem("Перейменувати", "⌘R", tip: "Або F2") { [weak self] in self?.renameSelection() }]
        case "batchRename": return Rename.menuItems(for: urls, in: self)
        case "archive": return Archive.menuItems(for: urls, in: self)
        case "convert":
            return Convert.menuItem(for: urls, window: { [weak self] in self?.window }, start: { u, o in app?.convert(u, o) }).map { [$0] } ?? []
        case "shelf": return urls.isEmpty ? [] : [keyedItem("Покласти на полицю", "⌘B") { app?.shelf.add(urls: urls) }]
        case "trash": return [keyedItem("Перемістити в Смітник", "⌘⌫") { app?.trashSelection() }]
        default: return []
        }
    }
}

// MARK: - views

final class FileTable: NSTableView {
    weak var pane: Pane?
    /// T29: the selection is drawn by the gliding bar under the rows, so rows paint no background of their own.
    var glideOn = false
    override func keyDown(with e: NSEvent) { if pane?.handleKey(e) != true { super.keyDown(with: e) } }
    override func becomeFirstResponder() -> Bool { if let pane { pane.host?.paneActivated(pane) }; return super.becomeFirstResponder() }
    override func menu(for e: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(e.locationInWindow, from: nil))
        if row >= 0, !selectedRowIndexes.contains(row) { selectRowIndexes([row], byExtendingSelection: false) }
        if row < 0 { deselectAll(nil); return pane?.folderMenu() }
        return pane?.contextMenu()
    }
    override func drawBackground(inClipRect r: NSRect) { T.bg.setFill(); r.fill() }
}

final class FileGrid: NSCollectionView {
    weak var pane: Pane?
    override func keyDown(with e: NSEvent) { if pane?.handleKey(e) != true { super.keyDown(with: e) } }
    override func becomeFirstResponder() -> Bool { if let pane { pane.host?.paneActivated(pane) }; return super.becomeFirstResponder() }
    override func mouseDown(with e: NSEvent) {
        super.mouseDown(with: e)
        if e.clickCount == 2 { pane?.openSelection() }
    }
    override func menu(for e: NSEvent) -> NSMenu? {
        if let ip = indexPathForItem(at: convert(e.locationInWindow, from: nil)) {
            if !selectionIndexPaths.contains(ip) { selectionIndexPaths = [ip] }
            return pane?.contextMenu()
        }
        selectionIndexPaths = []
        return pane?.folderMenu()
    }
}

final class FileRow: NSTableRowView {
    private var glide: Bool { (superview as? FileTable)?.glideOn == true }
    override func drawSelection(in r: NSRect) { if !glide { T.sel.setFill(); bounds.fill() } }
    override func drawBackground(in r: NSRect) {
        if glide {
            // The bar under the rows shows through; a selected row has no separator, as when it painted itself.
            if !isSelected { T.lineSoft.setFill(); NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill() }
            return
        }
        T.bg.setFill(); bounds.fill()
        T.lineSoft.setFill(); NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }
    override var isFlipped: Bool { true }
    override var isSelected: Bool { didSet { recolor() } }
    override func didAddSubview(_ v: NSView) { super.didAddSubview(v); recolor() }
    private func recolor() {
        for case let c as FileCell in subviews { c.selected = isSelected }
    }
}

final class FileCell: NSTableCellView {
    let text = label("", T.digits(11.5), T.fg2)
    var icon: NSImageView?
    var thumb: ScrubThumb?
    var selected = false { didSet { text.textColor = selected ? T.selFg : base } }
    private var base: NSColor = T.fg2
    /// The «Тип» column: a hint, quieter than the data next to it.
    var dim = false { didSet { base = dim ? T.muted : T.fg2; text.textColor = selected ? T.selFg : base } }
    /// T29: the thin bar of the file's share of the folder's biggest file, under the size.
    private let bar = NSView()
    private var barWidth: NSLayoutConstraint?
    private(set) var share: Double?
    func setShare(_ f: Double?) {
        share = f
        barWidth?.isActive = false
        barWidth = nil
        guard let f else { bar.isHidden = true; return }
        bar.isHidden = false
        bar.layer?.backgroundColor = T.accent.withAlphaComponent(0.35).cgColor
        let w = bar.widthAnchor.constraint(equalTo: widthAnchor, multiplier: CGFloat(min(1, f)))
        w.priority = .defaultHigh
        w.isActive = true
        barWidth = w
    }
    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        addSubview(text)
        text.lineBreakMode = id.rawValue.hasPrefix("name") ? .byTruncatingMiddle : .byTruncatingTail
        if id.rawValue == "nameMedia" {
            let t = ScrubThumb()
            addSubview(t); thumb = t
            base = T.fg
            NSLayoutConstraint.activate([
                t.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), t.centerYAnchor.constraint(equalTo: centerYAnchor),
                t.widthAnchor.constraint(equalToConstant: 68), t.heightAnchor.constraint(equalToConstant: 38),
                text.leadingAnchor.constraint(equalTo: t.trailingAnchor, constant: 10),
            ])
        } else if id.rawValue == "name" {
            let iv = NSImageView(); iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyUpOrDown
            addSubview(iv); icon = iv; imageView = iv
            base = T.fg
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), iv.centerYAnchor.constraint(equalTo: centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18), iv.heightAnchor.constraint(equalToConstant: 18),
                text.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
            ])
        } else {
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2).isActive = true
            if id.rawValue == "size" {
                bar.wantsLayer = true
                bar.translatesAutoresizingMaskIntoConstraints = false
                bar.layer?.cornerRadius = 1
                bar.isHidden = true
                addSubview(bar)
                NSLayoutConstraint.activate([
                    // Under the digits, from the right edge they end at: bars of one column share one baseline.
                    bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
                    bar.heightAnchor.constraint(equalToConstant: 2), bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 2),
                ])
            }
        }
        NSLayoutConstraint.activate([
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class FileHeader: NSTableHeaderView {
    override init(frame: NSRect) { super.init(frame: frame); self.frame.size.height = 26 }
    override func menu(for e: NSEvent) -> NSMenu? { (tableView as? FileTable)?.pane?.columnsMenu() }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) {
        T.bg.setFill(); bounds.fill()
        super.draw(r)
        T.line.setFill(); NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }
}

final class HeaderCell: NSTableHeaderCell {
    /// The sort of the column this cell heads: nil when the table is sorted by another column.
    private func sortState(in v: NSView) -> Bool? {
        guard let table = (v as? NSTableHeaderView)?.tableView,
              let col = table.tableColumns.first(where: { $0.headerCell === self }),
              let d = table.sortDescriptors.first, d.key == col.identifier.rawValue else { return nil }
        return d.ascending
    }
    // draw(withFrame:) is ours entirely, so AppKit never calls drawSortIndicator: the arrow is drawn here.
    override func draw(withFrame f: NSRect, in v: NSView) {
        T.bg.setFill(); f.fill()
        let asc = sortState(in: v)
        let a: [NSAttributedString.Key: Any] = [.font: T.ui(11.5, .semibold), .foregroundColor: asc == nil ? T.muted : T.accent]
        let s = NSAttributedString(string: stringValue, attributes: a)
        let h = s.size().height
        let arrow = asc.map { NSAttributedString(string: $0 ? "▲" : "▼", attributes: [.font: T.ui(8), .foregroundColor: T.accent]) }
        let aw = arrow.map { $0.size().width + 3 } ?? 0
        var rect = NSRect(x: f.minX + 4, y: f.midY - h / 2, width: max(0, f.width - 10 - aw), height: h)
        if alignment == .right { rect.origin.x = f.maxX - min(s.size().width, rect.width) - 6 - aw }
        s.draw(in: rect)
        if let arrow {
            let x = alignment == .right ? f.maxX - 6 - arrow.size().width : min(rect.minX + s.size().width + 3, f.maxX - arrow.size().width - 4)
            arrow.draw(at: NSPoint(x: x, y: f.midY - arrow.size().height / 2))
        }
    }
}

final class TabButton: Hit, NSDraggingSource {
    /// The pane and index this tab is (set for real tabs, not «+»).
    var dragSource: (() -> (Pane, Int)?)?
    private var downAt: NSPoint?
    override func mouseDown(with e: NSEvent) { downAt = e.locationInWindow }
    override func mouseDragged(with e: NSEvent) {
        guard let d = downAt, dragSource != nil, hypot(e.locationInWindow.x - d.x, e.locationInWindow.y - d.y) > 6,
              let (pane, i) = dragSource?() else { return }
        downAt = nil
        TabDrag.source = (pane, i)
        let item = NSPasteboardItem()
        item.setString(pane.tabs[i].url.path, forType: TabDrag.type)
        let di = NSDraggingItem(pasteboardWriter: item)
        let img = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) { cacheDisplay(in: bounds, to: rep); img.addRepresentation(rep) }
        di.setDraggingFrame(bounds, contents: img)
        beginDraggingSession(with: [di], event: e, source: self)
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
    /// Dropped nowhere (outside every Rustlift tab strip): the tab becomes its own window there.
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) {
        defer { TabDrag.source = nil }
        guard operation == [], let src = TabDrag.source else { return }
        TabDrag.tearOff(from: src.pane, index: src.index, at: p)
    }
    /// `pill`: the backing of the active tab is the gliding pill of the pane, not this button's own fill (T29).
    init(title: String, on: Bool, accent: Bool, pill: Bool = false) {
        super.init(frame: .zero)
        baseColor = on && !pill ? T.bg : .clear
        hoverColor = on ? (pill ? .clear : T.bg) : T.hover
        springy = !on || !pill
        radius = 4
        let l = label(title, T.ui(12, on ? .medium : .regular), on ? T.fg : T.muted)
        addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), l.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            l.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 28),
            widthAnchor.constraint(lessThanOrEqualToConstant: 220),
        ])
        if accent {
            let bar = Fill(T.accent)
            addSubview(bar)
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: topAnchor), bar.leadingAnchor.constraint(equalTo: leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 2),
            ])
        }
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class GridItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("GridItem")
    let thumb = ScrubThumb()
    let name = label("", T.ui(11.5), T.fg2)
    let badge = label("", T.digits(10.5, .medium), .white)
    var path = ""
    func setDuration(_ m: MediaInfo?) {
        let d = m.flatMap { $0.kind == "image" ? nil : Media.duration($0.duration) } ?? ""
        badge.stringValue = d.isEmpty ? "" : " \(d) "
        badge.isHidden = d.isEmpty
        thumb.duration = m?.duration ?? 0
        thumb.isVideo = m?.kind == "video"
    }
    override func loadView() {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.cornerRadius = 6
        name.alignment = .center
        badge.wantsLayer = true
        badge.drawsBackground = true
        badge.backgroundColor = NSColor(white: 0, alpha: 0.62)
        badge.isHidden = true
        v.addSubview(thumb); v.addSubview(name); v.addSubview(badge)
        NSLayoutConstraint.activate([
            badge.trailingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: -5),
            badge.bottomAnchor.constraint(equalTo: thumb.bottomAnchor, constant: -5),
        ])
        NSLayoutConstraint.activate([
            thumb.topAnchor.constraint(equalTo: v.topAnchor, constant: 6), thumb.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6),
            thumb.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -6), thumb.heightAnchor.constraint(equalToConstant: 110),
            name.topAnchor.constraint(equalTo: thumb.bottomAnchor, constant: 6), name.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4),
            name.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4),
        ])
        view = v
    }
    override var isSelected: Bool {
        didSet {
            view.layer?.backgroundColor = isSelected ? T.sel.cgColor : NSColor.clear.cgColor
            view.layer?.borderWidth = isSelected ? 1.5 : 0
            view.layer?.borderColor = T.accent.cgColor
            name.textColor = isSelected ? T.selFg : T.fg2
        }
    }
}

final class ClosureItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, key: String, action: @escaping () -> Void) {
        run = action
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// Asks for a name in a sheet; the part before the extension is preselected.
func askName(title: String, initial: String, in window: NSWindow, done: @escaping (String) -> Void) {
    let a = NSAlert()
    a.messageText = title
    a.addButton(withTitle: "Готово")
    a.addButton(withTitle: "Скасувати")
    let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
    f.stringValue = initial
    a.accessoryView = f
    a.window.initialFirstResponder = f
    a.beginSheetModal(for: window) { r in
        let v = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if r == .alertFirstButtonReturn, !v.isEmpty { done(v) }
    }
    DispatchQueue.main.async {
        if let editor = f.currentEditor() {
            let dot = (initial as NSString).range(of: ".", options: .backwards)
            editor.selectedRange = dot.location != NSNotFound && dot.location > 0 ? NSRange(location: 0, length: dot.location) : NSRange(location: 0, length: (initial as NSString).length)
        }
    }
}

/// A stack that fills its row but lets clicks on its empty part through to what lies under it (T23.1: the crumbs
/// take the whole row so hidden folders come back when the pane widens; a click past them still opens the path field).
final class PassStack: NSStackView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self ? nil : v
    }
}

/// A scroll view that says when it re-lays its scrollers (a vertical scroller appearing narrows the content).
final class TileScroll: NSScrollView {
    var onTile: (() -> Void)?
    private var lastWidth: CGFloat = 0
    override func tile() {
        super.tile()
        let w = contentSize.width
        if abs(w - lastWidth) > 0.5 { lastWidth = w; DispatchQueue.main.async { [weak self] in self?.onTile?() } }
    }
}

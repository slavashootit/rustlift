// «Дублікати»: the same file in several places across every catalogued disk (unplugged ones too).
// Copies on plugged-in disks are confirmed by content; on unplugged disks they are "probable" (size + name).
// Nothing is checked by default; «У Кошик» moves only what the user ticks, after a confirmation, and one
// confirmed copy of every group always stays.
import AppKit

struct DupPlace: Decodable, Hashable {
    let path: String
    let name: String
    let uuid: String
    let volume: String
    let mtime: Int64
    let online: Bool
    let sure: Bool
}

struct DupGroup: Decodable {
    let size: UInt64
    let name: String
    let kind: String
    let sure: Bool
    let hash: String
    var copies: [DupPlace]
    var wasted: UInt64
    var keep: Int
    let why: String
}

struct DupReport: Decodable {
    var groups: [DupGroup]
    let group_count: Int
    let wasted: UInt64
    let sure_wasted: UInt64
    let candidates: Int
    let hashed_bytes: UInt64
    let cache_hits: UInt64
    let millis: Double
    let cancelled: Bool
    let min_bytes: UInt64
}

struct DupStatus: Decodable {
    let running: Bool
    let phase: String
    let total_files: UInt64
    let done_files: UInt64
    let total_bytes: UInt64
    let done_bytes: UInt64
    let has_result: Bool
}

extension Core {
    static var dupesCache: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Rustlift/dupes-cache.json").path
    }
    /// Starts the background search; false if one is already running.
    static func dupesStart(minMB: UInt32, uuids: [String] = [], cache: String = dupesCache) -> Bool {
        let json = String(data: (try? JSONEncoder().encode(uuids)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        return (try? callPublic(rl_dupes_start(minMB, json, cache), Bool.self)) ?? false
    }
    static func dupesStatus() -> DupStatus? { try? callPublic(rl_dupes_status(), DupStatus.self) }
    static func dupesResult() throws -> DupReport { try callPublic(rl_dupes_result(), DupReport.self) }
    static func dupesCancel() { rl_dupes_cancel() }
}

/// `--selftest`: two copies and one look-alike in a throwaway folder → exactly one confirmed group of two.
func dupesSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("Дублі")
    try? fm.createDirectory(at: dir.appendingPathComponent("б"), withIntermediateDirectories: true)
    var bytes = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
    fm.createFile(atPath: dir.appendingPathComponent("кадр.mov").path, contents: bytes)
    fm.createFile(atPath: dir.appendingPathComponent("б/кадр копія.mov").path, contents: bytes)
    bytes[1_000_000] ^= 0xff
    fm.createFile(atPath: dir.appendingPathComponent("б/схожий.mov").path, contents: bytes)
    Core.indexScan(uuid: "SELFTEST-DUPES", name: "ДУБЛІ", roots: [dir.path])
    var until = Date().addingTimeInterval(10)
    while Core.indexStatus().contains(where: { $0.scanning }), Date() < until { usleep(20_000) }
    guard Core.dupesStart(minMB: 1, uuids: ["SELFTEST-DUPES"], cache: "") else { check("дублікати", false, "пошук не стартував"); return }
    until = Date().addingTimeInterval(20)
    while Core.dupesStatus()?.running == true, Date() < until { usleep(20_000) }
    guard let r = try? Core.dupesResult() else { check("дублікати", false, "немає звіту"); return }
    let g = r.groups.first
    check("дублікати", r.group_count == 1 && g?.sure == true && g?.copies.count == 2 && g?.wasted == 2_000_000,
          "\(r.group_count) груп, \(g?.copies.map(\.name).joined(separator: " + ") ?? "—")")
}

final class DupesWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    weak var app: AppDelegate?
    private var report: DupReport?
    private var shown: [Int] = []           // indexes into report.groups after filters
    private var selected: Int?              // index into report.groups
    private var marked: Set<String> = []    // paths ticked for the Trash
    private var timer: Timer?
    private var minMB: UInt32 = 1
    private var diskFilter = ""             // "" = all, else catalog uuid
    private var kindFilter = ""             // "" = all

    private let thresholds: [(String, UInt32)] = [("від 1 МБ", 1), ("від 10 МБ", 10), ("від 100 МБ", 100), ("від 1 ГБ", 1000)]
    private let kinds = ["", "video", "photo", "audio", "project", "archive", "other"]
    private let thresholdPop = NSPopUpButton()
    private let diskPop = NSPopUpButton()
    private let kindPop = NSPopUpButton()
    private let againBtn = NSButton(title: "Шукати знову", target: nil, action: nil)
    private let stopBtn = NSButton(title: "Зупинити", target: nil, action: nil)
    private let bar = ProgressBar()
    private let summary = label("", T.ui(13, .medium), T.fg)
    private let detail = label("", T.ui(11.5), T.muted)
    private let table = NSTableView()
    private let copiesTable = NSTableView()
    private let groupTitle = label("", T.ui(15, .semibold), T.fg)
    private let groupSub = label("", T.ui(11.5), T.muted)
    private let pickedL = label("", T.ui(11.5), T.fg2)
    private let trashBtn = NSButton(title: "У Кошик", target: nil, action: nil)

    convenience init(app: AppDelegate) {
        let w = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "Дублікати"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 900, height: 520)
        self.init(window: w)
        self.app = app
        build()
        w.center()
    }

    // MARK: layout

    private func build() {
        let root = Fill(T.bg)
        window!.contentView = root
        let top = Fill(T.chrome)
        let title = label("Дублікати", T.ui(15, .semibold), T.fg)
        for (p, items) in [(thresholdPop, thresholds.map(\.0)), (kindPop, kinds.map { $0.isEmpty ? "усі види" : (Kinds.names[$0] ?? $0) })] {
            p.removeAllItems(); p.addItems(withTitles: items)
        }
        diskPop.removeAllItems(); diskPop.addItem(withTitle: "усі диски")
        for p in [thresholdPop, diskPop, kindPop] {
            p.translatesAutoresizingMaskIntoConstraints = false; p.controlSize = .small; p.font = T.ui(11.5)
            p.target = self
        }
        thresholdPop.action = #selector(thresholdChanged)
        diskPop.action = #selector(filtersChanged)
        kindPop.action = #selector(filtersChanged)
        thresholdPop.toolTip = "Менші файли не перевіряються"
        for (b, a) in [(againBtn, #selector(searchAgain)), (stopBtn, #selector(stop))] {
            b.translatesAutoresizingMaskIntoConstraints = false; b.bezelStyle = .rounded; b.controlSize = .small
            b.target = self; b.action = a
        }
        bar.isHidden = true
        let bars = NSStackView(views: [thresholdPop, diskPop, kindPop, againBtn, stopBtn])
        bars.spacing = 8; bars.translatesAutoresizingMaskIntoConstraints = false
        [title, bars, bar].forEach(top.addSubview)
        let topLine = Fill(T.line)
        detail.lineBreakMode = .byTruncatingTail

        let col = NSTableColumn(identifier: .init("g")); col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil; table.backgroundColor = T.bg; table.rowHeight = 44
        table.intercellSpacing = .zero; table.selectionHighlightStyle = .regular
        table.dataSource = self; table.delegate = self
        let scroll = NSScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.autohidesScrollers = true

        let side = Fill(T.chrome)
        let border = Fill(T.line)
        groupSub.maximumNumberOfLines = 2; groupSub.lineBreakMode = .byWordWrapping
        let c2 = NSTableColumn(identifier: .init("c")); c2.resizingMask = .autoresizingMask
        copiesTable.addTableColumn(c2)
        copiesTable.headerView = nil; copiesTable.backgroundColor = T.chrome; copiesTable.rowHeight = 62
        copiesTable.usesAutomaticRowHeights = true
        // Right click on a copy: where exactly it is, and go there (T22: «щоб точно знати, яку копію видалити»).
        let rowMenu = NSMenu(); rowMenu.delegate = self
        copiesTable.menu = rowMenu
        copiesTable.intercellSpacing = .zero; copiesTable.selectionHighlightStyle = .none
        copiesTable.dataSource = self; copiesTable.delegate = self
        copiesTable.target = self; copiesTable.doubleAction = #selector(revealCopy)
        let s2 = NSScrollView(); s2.translatesAutoresizingMaskIntoConstraints = false
        s2.documentView = copiesTable; s2.hasVerticalScroller = true; s2.drawsBackground = false; s2.autohidesScrollers = true
        pickedL.maximumNumberOfLines = 2; pickedL.lineBreakMode = .byWordWrapping
        trashBtn.translatesAutoresizingMaskIntoConstraints = false
        trashBtn.bezelStyle = .rounded; trashBtn.controlSize = .large
        trashBtn.target = self; trashBtn.action = #selector(trashMarked)
        trashBtn.isEnabled = false
        let foot = label("Відмічаєш сам: типово нічого не відмічено. Файли йдуть у Кошик, звідти їх можна повернути. Одна точна копія лишається завжди; копії на відключених дисках і «ймовірні» лише показуються. Двічі клікни — показати в панелі.", T.ui(10.5), T.off)
        foot.maximumNumberOfLines = 4; foot.lineBreakMode = .byWordWrapping
        [border, groupTitle, groupSub, s2, pickedL, trashBtn, foot].forEach(side.addSubview)

        [top, topLine, summary, detail, scroll, side].forEach(root.addSubview)
        let pad: CGFloat = 18
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor), top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor), top.heightAnchor.constraint(equalToConstant: 64),
            title.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 84), title.centerYAnchor.constraint(equalTo: bars.centerYAnchor),
            bars.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 22), bars.bottomAnchor.constraint(equalTo: top.bottomAnchor, constant: -14),
            bars.trailingAnchor.constraint(lessThanOrEqualTo: top.trailingAnchor, constant: -16),
            bar.leadingAnchor.constraint(equalTo: top.leadingAnchor), bar.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: top.bottomAnchor), bar.heightAnchor.constraint(equalToConstant: 2),
            topLine.topAnchor.constraint(equalTo: top.bottomAnchor), topLine.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topLine.trailingAnchor.constraint(equalTo: root.trailingAnchor), topLine.heightAnchor.constraint(equalToConstant: 1),
            summary.topAnchor.constraint(equalTo: topLine.bottomAnchor, constant: 12), summary.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            summary.trailingAnchor.constraint(lessThanOrEqualTo: side.leadingAnchor, constant: -12),
            detail.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 3), detail.leadingAnchor.constraint(equalTo: summary.leadingAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: side.leadingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 10), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: side.leadingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            side.topAnchor.constraint(equalTo: topLine.bottomAnchor), side.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            side.trailingAnchor.constraint(equalTo: root.trailingAnchor), side.widthAnchor.constraint(equalToConstant: 470),
            border.topAnchor.constraint(equalTo: side.topAnchor), border.bottomAnchor.constraint(equalTo: side.bottomAnchor),
            border.leadingAnchor.constraint(equalTo: side.leadingAnchor), border.widthAnchor.constraint(equalToConstant: 1),
            groupTitle.topAnchor.constraint(equalTo: side.topAnchor, constant: 14), groupTitle.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: pad),
            groupTitle.trailingAnchor.constraint(lessThanOrEqualTo: side.trailingAnchor, constant: -pad),
            groupSub.topAnchor.constraint(equalTo: groupTitle.bottomAnchor, constant: 4), groupSub.leadingAnchor.constraint(equalTo: groupTitle.leadingAnchor),
            groupSub.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            s2.topAnchor.constraint(equalTo: groupSub.bottomAnchor, constant: 10), s2.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 1),
            s2.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            pickedL.topAnchor.constraint(equalTo: s2.bottomAnchor, constant: 12), pickedL.leadingAnchor.constraint(equalTo: groupTitle.leadingAnchor),
            pickedL.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            trashBtn.topAnchor.constraint(equalTo: pickedL.bottomAnchor, constant: 10), trashBtn.leadingAnchor.constraint(equalTo: groupTitle.leadingAnchor),
            trashBtn.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            foot.topAnchor.constraint(equalTo: trashBtn.bottomAnchor, constant: 10), foot.leadingAnchor.constraint(equalTo: groupTitle.leadingAnchor),
            foot.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            foot.bottomAnchor.constraint(equalTo: side.bottomAnchor, constant: -14),
        ])
        showGroup()
    }

    // MARK: search

    func show() {
        window?.makeKeyAndOrderFront(nil)
        rebuildDisks()
        if report == nil, Core.dupesStatus()?.running != true { start() } else { poll() }
    }

    private func start() {
        if Core.indexStatus().filter({ $0.files > 0 }).isEmpty {
            summary.stringValue = "Ще немає жодного каталогу — дочекайся індексації дисків."
            return
        }
        guard Core.dupesStart(minMB: minMB) else { poll(); return }
        report = nil; selected = nil; marked = []
        shown = []; table.reloadData(); showGroup()
        poll()
    }

    @objc private func searchAgain() { start() }
    @objc private func stop() { Core.dupesCancel() }

    @objc private func thresholdChanged() {
        minMB = thresholds[max(thresholdPop.indexOfSelectedItem, 0)].1
        if Core.dupesStatus()?.running == true { Core.dupesCancel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.start() }
    }

    private func poll() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] t in
            guard let self, let s = Core.dupesStatus() else { t.invalidate(); return }
            self.showProgress(s)
            if !s.running {
                t.invalidate()
                if s.has_result, let r = try? Core.dupesResult() { self.load(r) }
            }
        }
        timer?.fire()
    }

    private func showProgress(_ s: DupStatus) {
        againBtn.isEnabled = !s.running
        stopBtn.isHidden = !s.running
        bar.isHidden = !s.running
        guard s.running else { return }
        let step: String
        switch s.phase {
        case "size": step = "Шукаю файли однакового розміру в каталогах…"
        case "partial": step = "Звіряю початок і кінець: \(count(s.done_files)) з \(count(s.total_files))"
        case "full": step = "Звіряю повністю: \(count(s.done_files)) з \(count(s.total_files)) · \(T.size(s.done_bytes)) з \(T.size(s.total_bytes))"
        default: step = "Збираю групи…"
        }
        summary.stringValue = step
        detail.stringValue = "Лише читаю файли на підключених дисках, нічого не змінюю."
        bar.fraction = s.total_bytes > 0 ? Double(s.done_bytes) / Double(s.total_bytes) : 0
    }

    private func load(_ r: DupReport) {
        report = r
        marked = marked.filter { p in r.groups.contains { $0.copies.contains { $0.path == p } } }
        rebuildDisks()
        applyFilters()
    }

    private func rebuildDisks() {
        let cats = Core.indexStatus().filter { $0.files > 0 }
        let keep = diskFilter
        diskPop.removeAllItems()
        diskPop.addItem(withTitle: "усі диски")
        diskPop.lastItem?.representedObject = ""
        for c in cats.sorted(by: { $0.name < $1.name }) {
            let online = app?.sidebar.volumes.first { ($0.uuid.isEmpty ? "name:\($0.name)" : $0.uuid) == c.uuid }?.online ?? false
            diskPop.addItem(withTitle: (c.name.isEmpty ? "Диск" : c.name) + (online ? "" : " (у шухляді)"))
            diskPop.lastItem?.representedObject = c.uuid
        }
        if let i = diskPop.itemArray.firstIndex(where: { ($0.representedObject as? String) == keep }) { diskPop.selectItem(at: i) }
    }

    @objc private func filtersChanged() {
        diskFilter = (diskPop.selectedItem?.representedObject as? String) ?? ""
        kindFilter = kinds[max(kindPop.indexOfSelectedItem, 0)]
        applyFilters()
    }

    private func applyFilters() {
        guard let r = report else { return }
        let keepSel = selected
        shown = r.groups.indices.filter { i in
            let g = r.groups[i]
            return g.copies.count >= 2 && (kindFilter.isEmpty || g.kind == kindFilter)
                && (diskFilter.isEmpty || g.copies.contains { $0.uuid == diskFilter })
        }
        let wasted = shown.reduce(UInt64(0)) { $0 + r.groups[$1].wasted }
        let sure = shown.reduce(UInt64(0)) { acc, i in
            let g = r.groups[i]
            return acc + g.size * UInt64(max(g.copies.filter(\.sure).count, 1) - 1)
        }
        let filtered = !diskFilter.isEmpty || !kindFilter.isEmpty
        summary.stringValue = shown.isEmpty
            ? (r.cancelled ? "Зупинено — дублікатів поки не знайдено." : "Дублікатів не знайдено ✓")
            : "\(DupesWindow.num(shown.count)) груп · можна звільнити \(T.size(wasted)) (точно \(T.size(sure)))\(filtered ? " — з фільтром" : "")"
        var d = "Перевірено \(DupesWindow.num(r.candidates)) файлів \(thresholds.first { $0.1 == minMB }?.0 ?? "") · прочитано \(T.size(r.hashed_bytes))"
        if r.cache_hits > 0 { d += " · з пам'яті \(DupesWindow.num(Int(r.cache_hits)))" }
        d += " · \(String(format: "%.1f", r.millis / 1000)) с"
        if r.cancelled { d += " · зупинено, список неповний" }
        if r.group_count > r.groups.count { d += " · показано \(r.groups.count) найбільших з \(r.group_count)" }
        detail.stringValue = d
        table.reloadData()
        if let s = keepSel, let row = shown.firstIndex(of: s) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        } else if !shown.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
        } else { selected = nil; showGroup() }
    }

    // MARK: group panel

    private var group: DupGroup? { selected.flatMap { report?.groups.indices.contains($0) == true ? report?.groups[$0] : nil } }

    private func showGroup() {
        guard let g = group else {
            groupTitle.stringValue = "Копії"
            groupSub.stringValue = "Обери групу ліворуч."
            copiesTable.reloadData(); updatePicked(); return
        }
        groupTitle.stringValue = g.name
        let disks = Set(g.copies.map(\.volume)).sorted().joined(separator: ", ")
        let kind = g.sure ? "точні копії (зміст звірено)" : "є ймовірні копії (той самий розмір і назва, зміст не звірено)"
        groupSub.stringValue = "\(T.size(g.size)) × \(g.copies.count) · звільнить \(T.size(g.wasted)) · \(kind) · \(disks)"
        copiesTable.reloadData()
        updatePicked()
    }

    /// A copy can be ticked only when its content is confirmed and the disk is plugged in.
    private func tickable(_ c: DupPlace) -> Bool { c.sure && c.online }

    private func updatePicked() {
        let all = (report?.groups ?? []).flatMap(\.copies).filter { marked.contains($0.path) }
        let sizes = (report?.groups ?? []).reduce(UInt64(0)) { acc, g in acc + g.size * UInt64(g.copies.filter { marked.contains($0.path) }.count) }
        pickedL.stringValue = all.isEmpty ? "Нічого не відмічено." : "Відмічено \(all.count) · \(T.size(sizes)) звільниться"
        trashBtn.title = all.isEmpty ? "У Кошик" : "У Кошик (\(all.count) · \(T.size(sizes)))"
        trashBtn.isEnabled = !all.isEmpty
    }

    @objc private func toggleCopy(_ b: NSButton) {
        guard let g = group, g.copies.indices.contains(b.tag) else { return }
        let c = g.copies[b.tag]
        if b.state == .on {
            let left = g.copies.filter { tickable($0) && !marked.contains($0.path) && $0.path != c.path }
            guard tickable(c), !left.isEmpty else {
                b.state = .off; NSSound.beep()
                pickedL.stringValue = "Одна точна копія має лишитися — цю відмітити не можна."
                return
            }
            marked.insert(c.path)
        } else { marked.remove(c.path) }
        updatePicked()
    }

    @objc private func revealCopy() { reveal(row: copiesTable.clickedRow, newTab: false) }

    /// «Перейти в теку»: the copy's folder in the active pane (or a new tab), the file selected.
    private func reveal(row r: Int, newTab: Bool) {
        guard let g = group, g.copies.indices.contains(r) else { return }
        let c = g.copies[r]
        guard FileManager.default.fileExists(atPath: c.path) else {
            app?.showInfo("Диск не підключено", "«\(c.name)» лежить на \(c.volume). Підключи диск, і подвійний клік покаже файл у панелі.")
            return
        }
        if newTab { app?.active.newTab() }
        app?.reveal(URL(fileURLWithPath: c.path))
    }

    @objc private func goButton(_ b: NSButton) { reveal(row: b.tag, newTab: false) }
    @objc private func copyPathButton(_ b: NSButton) {
        guard let g = group, g.copies.indices.contains(b.tag) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(g.copies[b.tag].path, forType: .string)
        app?.note("Скопійовано повний шлях: \(g.copies[b.tag].path)")
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        let r = copiesTable.clickedRow
        guard let g = group, g.copies.indices.contains(r) else { return }
        let c = g.copies[r]
        let here = FileManager.default.fileExists(atPath: c.path)
        let path = NSMenuItem(title: c.path, action: nil, keyEquivalent: ""); path.isEnabled = false
        m.addItem(path)
        m.addItem(.separator())
        for (t, icon, run) in [("Перейти в теку", "folder", { [weak self] in self?.reveal(row: r, newTab: false) }),
                               ("Відкрити теку в новій вкладці", "plus.square.on.square", { [weak self] in self?.reveal(row: r, newTab: true) }),
                               ("Показати у Finder", "macwindow", { DefaultViewer.revealInFinder([URL(fileURLWithPath: c.path)]) })] as [(String, String, () -> Void)] {
            let i = ClosureItem(title: t, key: "", action: run)
            i.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            i.isEnabled = here
            m.addItem(i)
        }
        let cp = ClosureItem(title: "Копіювати повний шлях", key: "") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c.path, forType: .string)
        }
        cp.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        m.addItem(cp)
    }

    // MARK: trash (only on the user's click, after confirmation)

    @objc private func trashMarked() {
        guard var r = report, !marked.isEmpty else { return }
        let fm = FileManager.default
        let picked = r.groups.flatMap(\.copies).filter { marked.contains($0.path) && tickable($0) && fm.fileExists(atPath: $0.path) }
        guard !picked.isEmpty else { marked = []; updatePicked(); return }
        // Never all confirmed copies of a group.
        for g in r.groups where g.copies.contains(where: { marked.contains($0.path) }) {
            if !g.copies.contains(where: { tickable($0) && !marked.contains($0.path) }) {
                app?.showInfo("Одна копія має лишитися", "У групі «\(g.name)» відмічено всі точні копії. Зніми позначку з тієї, яку лишаєш.")
                return
            }
        }
        let a = NSAlert()
        a.messageText = "Перемістити \(picked.count) файлів у Кошик?"
        let list = picked.prefix(12).map { "• \($0.volume): \($0.path)" }.joined(separator: "\n")
        a.informativeText = list + (picked.count > 12 ? "\n… і ще \(picked.count - 12)" : "") + "\n\nУ кожній групі лишається щонайменше одна точна копія. З Кошика файли можна повернути."
        a.addButton(withTitle: "У Кошик")
        a.addButton(withTitle: "Скасувати")
        a.alertStyle = .warning
        a.beginSheetModal(for: window!) { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else { return }
            var failed: [String] = []
            var done: Set<String> = []
            for c in picked {
                do { try fm.trashItem(at: URL(fileURLWithPath: c.path), resultingItemURL: nil); done.insert(c.path) }
                catch { failed.append("\(c.name): \(error.localizedDescription)") }
            }
            for i in r.groups.indices {
                r.groups[i].copies.removeAll { done.contains($0.path) }
                let n = r.groups[i].copies.count
                r.groups[i].wasted = n > 1 ? r.groups[i].size * UInt64(n - 1) : 0
                r.groups[i].keep = min(r.groups[i].keep, max(n - 1, 0))
            }
            self.marked.subtract(done)
            self.report = r
            self.applyFilters()
            self.updatePicked()
            let touched = Set(picked.filter { done.contains($0.path) }.map(\.uuid))
            let vols = self.app?.sidebar.volumes.filter { touched.contains($0.uuid.isEmpty ? "name:\($0.name)" : $0.uuid) && $0.online } ?? []
            if !vols.isEmpty { self.app?.indexVolumes(vols, force: true) }
            if !failed.isEmpty { self.app?.showInfo("Не все вдалося", failed.prefix(8).joined(separator: "\n")) }
        }
    }

    /// Exact number with thin groups: 2 474, not «2 тис.».
    static func num(_ n: Int) -> String {
        T.num(n)
    }

    // MARK: tables

    func tableView(_ t: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { t === table ? AmberRow() : nil }

    func numberOfRows(in t: NSTableView) -> Int { t === table ? shown.count : (group?.copies.count ?? 0) }

    func tableViewSelectionDidChange(_ n: Notification) {
        guard (n.object as? NSTableView) === table else { return }
        let r = table.selectedRow
        selected = r >= 0 && r < shown.count ? shown[r] : nil
        showGroup()
    }

    func tableView(_ t: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        t === table ? groupRow(row) : copyRow(row)
    }

    private func groupRow(_ row: Int) -> NSView? {
        guard let r = report, row < shown.count else { return nil }
        let g = r.groups[shown[row]]
        let v = NSView()
        let dot = Fill(Kinds.color(g.kind)); dot.wantsLayer = true; dot.layer?.cornerRadius = 2
        let name = label(g.name, T.ui(13), T.fg)
        let disks = Set(g.copies.map(\.volume)).sorted().joined(separator: " · ")
        let sub = label("\(T.size(g.size)) × \(g.copies.count) · \(disks)", T.ui(11.5), T.muted)
        let free = label(T.size(g.wasted), T.digits(11.5), g.wasted >= 1_000_000_000 ? T.accent : T.fg2)
        free.alignment = .right
        let tag = label(g.sure ? "" : "ймовірно", T.ui(10.5, .medium), T.accent)
        [dot, name, sub, free, tag].forEach(v.addSubview)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        free.setContentCompressionResistancePriority(.required, for: .horizontal)
        tag.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 18), dot.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8), dot.heightAnchor.constraint(equalToConstant: 8),
            name.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 9), name.topAnchor.constraint(equalTo: v.topAnchor, constant: 5),
            name.trailingAnchor.constraint(lessThanOrEqualTo: tag.leadingAnchor, constant: -8),
            sub.leadingAnchor.constraint(equalTo: name.leadingAnchor), sub.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: free.leadingAnchor, constant: -10),
            tag.trailingAnchor.constraint(equalTo: free.leadingAnchor, constant: -10), tag.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            free.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -18), free.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    private func copyRow(_ row: Int) -> NSView? {
        guard let g = group, g.copies.indices.contains(row) else { return nil }
        let c = g.copies[row]
        let v = NSView()
        let box = checkBox("", target: self, action: #selector(toggleCopy(_:)))
        box.tag = row
        box.state = marked.contains(c.path) ? .on : .off
        box.isEnabled = tickable(c)
        box.toolTip = tickable(c) ? "Відмітити, щоб прибрати в Кошик" : (c.online ? "Зміст не звірено — лише показую" : "Диск у шухляді — лише показую")
        box.translatesAutoresizingMaskIntoConstraints = false
        let ic = symbol(c.volume == "Macintosh HD" ? "internaldrive" : "externaldrive", 12, c.online ? T.fg2 : T.off)
        let disk = label(c.volume + (c.online ? "" : " · у шухляді") + (c.sure ? "" : " · ймовірно"), T.ui(11.5, .medium), c.online ? T.fg : T.muted)
        // The whole folder path, wrapped (never cut): which copy is which must be clear before anything goes to the Trash.
        let folder = (c.path as NSString).deletingLastPathComponent
        let path = NSTextField(wrappingLabelWithString: folder + "/")
        path.font = T.digits(10.5); path.textColor = T.fg2
        path.isSelectable = true
        path.translatesAutoresizingMaskIntoConstraints = false
        path.maximumNumberOfLines = 0
        path.toolTip = c.path
        let file = label(c.name, T.ui(11.5), T.fg)
        file.lineBreakMode = .byTruncatingMiddle
        let go = NSButton(title: "Перейти в теку", target: self, action: #selector(goButton(_:)))
        let cp = NSButton(title: "Копіювати шлях", target: self, action: #selector(copyPathButton(_:)))
        for b in [go, cp] {
            b.bezelStyle = .rounded; b.controlSize = .small; b.tag = row
            b.translatesAutoresizingMaskIntoConstraints = false
        }
        go.isEnabled = c.online
        go.toolTip = c.online ? "Відкрити теку в панелі й виділити цей файл" : "Диск у шухляді — підключи його"
        let btns = NSStackView(views: [go, cp]); btns.spacing = 8; btns.translatesAutoresizingMaskIntoConstraints = false
        let date = label(T.when(Int64(c.mtime)), T.digits(10.5), T.muted)
        let keep = label(row == g.keep ? "лишити — \(g.why)" : "", T.ui(11.5, .medium), T.ok)
        [box, ic, disk, path, file, date, keep, btns].forEach(v.addSubview)
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        disk.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        keep.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 14), box.topAnchor.constraint(equalTo: v.topAnchor, constant: 8),
            ic.leadingAnchor.constraint(equalTo: box.trailingAnchor, constant: 4), ic.centerYAnchor.constraint(equalTo: disk.centerYAnchor),
            ic.widthAnchor.constraint(equalToConstant: 16),
            disk.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 6), disk.topAnchor.constraint(equalTo: v.topAnchor, constant: 8),
            disk.trailingAnchor.constraint(lessThanOrEqualTo: keep.leadingAnchor, constant: -8),
            keep.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -16), keep.centerYAnchor.constraint(equalTo: disk.centerYAnchor),
            path.leadingAnchor.constraint(equalTo: disk.leadingAnchor), path.topAnchor.constraint(equalTo: disk.bottomAnchor, constant: 3),
            path.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -16),
            file.leadingAnchor.constraint(equalTo: disk.leadingAnchor), file.topAnchor.constraint(equalTo: path.bottomAnchor, constant: 1),
            file.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -16),
            date.leadingAnchor.constraint(equalTo: disk.leadingAnchor), date.topAnchor.constraint(equalTo: file.bottomAnchor, constant: 3),
            btns.leadingAnchor.constraint(equalTo: disk.leadingAnchor), btns.topAnchor.constraint(equalTo: date.bottomAnchor, constant: 6),
            btns.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -10),
        ])
        return v
    }
}

/// Selected row in «Монтажна» colours instead of the system blue.
final class AmberRow: NSTableRowView {
    override func drawSelection(in r: NSRect) {
        T.sel.setFill(); bounds.fill()
        T.accent.setFill(); NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }
    override var isEmphasized: Bool { get { false } set {} }
}

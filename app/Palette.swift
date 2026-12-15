// ⌘K palette (T17): every action by a few letters, like Spotlight but for things to do inside Rustlift.
// The actions come from the one registry (Actions.all, T15) plus what fits the selection (conversions, archives,
// «Відкрити в…»); switched-off features leave theirs out. Ranking lives in the core (palette.rs): either keyboard
// layout, Ukrainian and English synonyms, what fits the selection first, then recent. No match → the assistant.
import AppKit

struct PalItem: Encodable { let id: String; let title: String; let group: String; let words: [String]; let context: Bool; let recent: UInt32? }
struct PalHit: Decodable { let id: String; let score: Double }

extension Core {
    static func paletteRank(_ items: [PalItem], _ q: String, limit: Int) -> [PalHit] {
        (try? callPublic(rl_palette_rank(navJSON(items), q, UInt32(limit)), [PalHit].self)) ?? []
    }
}

struct PaletteAction {
    let id: String
    let title: String
    let group: String
    var key = ""
    var words: [String] = []
    var context = false
    /// ⌘↵: the alternative (a folder in a new tab); nil = the same as ↵.
    var alt: (() -> Void)?
    let run: () -> Void
}

/// What the palette works on: the registry, the active pane and its selection, disks and projects.
struct PaletteContext {
    var acts: [Act]
    var pane: Pane?
    var selection: [URL]
    var volumes: [Volume] = []
    var disks: [Archive.Action] = []
    /// T33: «Підключити X» for saved servers, «Від'єднати X» for connected ones.
    var servers: [Archive.Action] = []
    var projects: [Project] = []
    /// Starts a conversion (the app's job tracking; selftest — the core directly).
    var convert: ([URL], ConvOpts) -> Void = { _, _ in }
    var window: () -> NSWindow? = { nil }
    var reindex: (Volume) -> Void = { _ in }
    var addToProject: (String, String?) -> Void = { _, _ in }
    var openProject: (Project) -> Void = { _ in }
    var duplicate: ([URL], URL) -> Void = { _, _ in }
}

enum Palette {
    static let groups = ["Повторити", "Перейти", "Файли", "Відправити", "Перетворити", "Архіви", "Знайти тут", "Диски", "Проєкти", "Вигляд"]

    /// The group of a registry action by its id. Every id must land in one of `groups` (selftest checks).
    static func group(for id: String) -> String {
        let p = id.split(separator: ".").first.map(String.init) ?? id
        switch p {
        case "nav", "go", "tab", "folder": return "Перейти"
        case "file", "edit", "rename", "fav", "job", "open": return "Файли"
        case "convert": return "Перетворити"
        case "archive": return "Архіви"
        case "tool", "changes", "search", "find": return id == "tool.space" ? "Диски" : "Знайти тут"
        case "disk", "index", "server": return "Диски"
        case "project": return "Проєкти"
        case "shelf": return id == "shelf.toggle" ? "Вигляд" : "Файли"
        case "view", "app", "feature", "look", "palette": return "Вигляд"
        case "repeat": return "Повторити"
        case "send": return "Відправити"
        default: return "Інше"
        }
    }

    /// English names and other words a person may type (the core adds synonyms on top).
    static func words(for id: String) -> [String] {
        switch id {
        case "send.telegram": return ["telegram", "тг", "телеграм", "надіслати", "send"]
        case "send.drive", "send.driveLast": return ["google drive", "drive", "диск", "гугл", "на диск", "upload", "вивантажити"]
        case "file.trash": return ["trash", "delete"]
        case "edit.undo": return ["undo"]
        case "file.newFolder": return ["new folder", "mkdir"]
        case "file.newFolderWith": return ["у теку", "в папку", "скласти", "додати в теку", "new folder with selection"]
        case "nav.jump": return ["go to folder", "cd"]
        case "edit.copyPath": return ["copy path"]
        case "view.hidden": return ["hidden files", "dotfiles"]
        case "view.panes": return ["one pane", "two panes", "split"]
        case "tool.space": return ["disk space", "storage"]
        case "index.refresh": return ["reindex", "rescan"]
        case "server.connect": return ["connect to server", "smb", "nas", "webdav", "network", "сервер", "мережа", "мережевий диск", "підключити", "підключитися"]
        case "search.focus": return ["search", "find"]
        default: return []
        }
    }

    static let icons: [String: String] = [
        "Повторити": "arrow.clockwise", "Перейти": "arrow.turn.down.right", "Файли": "doc", "Перетворити": "arrow.triangle.2.circlepath",
        "Архіви": "archivebox", "Знайти тут": "magnifyingglass", "Диски": "externaldrive", "Проєкти": "folder.badge.person.crop", "Вигляд": "eye",
    ]

    // MARK: recent

    static var recent: [String] {
        get { UserDefaults.standard.stringArray(forKey: "paletteRecent") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(12)), forKey: "paletteRecent") }
    }
    /// The last action done on files, for «Повторити» on a new selection.
    static var last: String? {
        get { UserDefaults.standard.string(forKey: "paletteLast") }
        set { UserDefaults.standard.set(newValue, forKey: "paletteLast") }
    }

    static func used(_ a: PaletteAction, selection: [URL]) {
        guard !a.id.hasPrefix("folder.") && a.id != "ask" && a.id != "repeat" else { return }
        recent = [a.id] + recent.filter { $0 != a.id }
        if !selection.isEmpty, ["Файли", "Перетворити", "Архіви"].contains(a.group), !["edit.undo", "file.newFolder"].contains(a.id) { last = a.id }
    }

    // MARK: building

    static let openWith: [(String, String, [String])] = [
        ("DaVinci Resolve", "davinci", ["com.blackmagic-design.DaVinciResolve", "com.blackmagic-design.DaVinciResolveLite"]),
        ("Blender", "blender", ["org.blenderfoundation.blender"]),
        ("Перегляді", "preview", ["com.apple.Preview"]),
    ]

    // swiftlint:disable:next function_body_length
    static func build(_ c: PaletteContext) -> [PaletteAction] {
        var out: [PaletteAction] = []
        var seen = Set<String>()
        func add(_ a: PaletteAction) { if seen.insert(a.id).inserted { out.append(a) } }
        let sel = c.selection
        let files = sel.filter { !$0.hasDirectoryPath }
        let pane = c.pane
        let inArchive = pane?.archive != nil

        // Context first in the list (the core ranks them up anyway): conversions, archives, open with.
        if Prefs.on(.convert), !files.isEmpty, !inArchive {
            for t in Core.convertTargets(files.map(\.path)) {
                let title = "Перетворити: " + t.title.replacingOccurrences(of: "…", with: "") + (t.count < files.count ? "  (\(t.count) з \(files.count))" : "")
                add(PaletteAction(id: "convert.\(t.id)", title: title, group: "Перетворити", words: [t.id, t.group], context: true) {
                    var o = Convert.remembered(t.id)
                    o.target = t.id
                    if Convert.withOptions.contains(t.id), let w = c.window() {
                        Convert.ask(t, files: t.count, options: o, in: w, urls: files) { o in Convert.remember(o); c.convert(files, o) }
                    } else { c.convert(files, o) }
                })
            }
        }
        if Prefs.on(.archives), let pane, !sel.isEmpty {
            for a in Archive.actions(for: sel, in: pane) {
                let ctx = ["archive.extract", "archive.browse", "archive.extractHere", "archive.extractOther"].contains(a.id)
                add(PaletteAction(id: a.id, title: a.title, group: "Архіви", key: a.key, words: ["archive"], context: ctx, run: a.run))
            }
        }
        if !files.isEmpty, !inArchive {
            for (name, id, bundles) in openWith {
                guard let app = bundles.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first else { continue }
                add(PaletteAction(id: "open.\(id)", title: "Відкрити в \(name)", group: "Файли", words: [id, "open with"], context: true) {
                    NSWorkspace.shared.open(files, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
                })
            }
        }

        // The registry (menus and toolbar come from the same list).
        for a in c.acts where !a.isSeparator && Prefs.on(a.feature) && !["app.about"].contains(a.id) {
            add(PaletteAction(id: a.id, title: a.title, group: group(for: a.id), key: a.keyLabel, words: words(for: a.id),
                              context: a.id == "rename.batch" && sel.count > 1, run: a.run))
        }

        // Palette-only: files.
        if let pane, !inArchive {
            if !sel.isEmpty {
                add(PaletteAction(id: "file.finder", title: "Показати у Finder", group: "Файли", words: ["reveal"]) {
                    DefaultViewer.revealInFinder(sel)
                })
                add(PaletteAction(id: "file.duplicate", title: "Дублювати", group: "Файли", words: ["duplicate", "копія поруч"]) {
                    c.duplicate(sel, pane.tab.url)
                })
            }
            add(PaletteAction(id: "find.big", title: "Великі файли тут (за розміром)", group: "Знайти тут", words: ["sort by size", "big files"]) {
                pane.sortBy("size", ascending: false)
            })
            add(PaletteAction(id: "find.recent", title: "Нові файли тут (за датою)", group: "Знайти тут", words: ["sort by date", "recent"]) {
                pane.sortBy("mtime", ascending: false)
            })
        }
        // Disks: eject each, read the active pane's disk again.
        for d in c.disks where Prefs.on(.eject) { add(PaletteAction(id: d.id, title: d.title, group: "Диски", key: d.key, words: ["eject"], run: d.run)) }
        for s in c.servers { add(PaletteAction(id: s.id, title: s.title, group: "Диски", words: ["server", "smb", "nas", "network", "сервер", "мережа", "disconnect", "від'єднати"], run: s.run)) }
        if let pane {
            let here = pane.tab.url.standardizedFileURL.path
            if let v = c.volumes.filter({ $0.online && (here == $0.path || here.hasPrefix($0.path == "/" ? "/" : $0.path + "/")) }).max(by: { $0.path.count < $1.path.count }) {
                add(PaletteAction(id: "disk.reindex", title: "Перечитати диск \(v.name)", group: "Диски", words: ["reindex", "rescan"]) { c.reindex(v) })
            }
        }
        // Projects: open each; this folder → a new project or into one.
        var names = Set<String>()
        for p in c.projects where names.insert(p.name).inserted {
            add(PaletteAction(id: "project.open.\(p.id)", title: "Відкрити проєкт «\(p.name)»", group: "Проєкти", words: ["open project"]) { c.openProject(p) })
        }
        for h in Core.projectsSuggest("", limit: 40) where names.insert(h.name).inserted {
            let p = Project(id: "found-\(h.name)", name: h.name, folders: h.folders)
            add(PaletteAction(id: "project.open.found.\(h.name)", title: "Відкрити проєкт «\(h.name)»", group: "Проєкти", words: ["open project"]) { c.openProject(p) })
        }
        if let pane, !inArchive {
            let folder = pane.tab.url.path
            add(PaletteAction(id: "project.new", title: "Зробити цю теку проєктом", group: "Проєкти", words: ["new project"]) { c.addToProject(folder, nil) })
            for p in c.projects {
                add(PaletteAction(id: "project.add.\(p.id)", title: "Додати цю теку до проєкту «\(p.name)»", group: "Проєкти", words: ["add folder"]) { c.addToProject(folder, p.id) })
            }
        }
        // Look: density, every feature on/off.
        for (id, name) in [("compact", "щільно"), ("normal", "звично"), ("roomy", "просторо")] where Prefs.s.look.density != id {
            add(PaletteAction(id: "look.density.\(id)", title: "Рядки: \(name)", group: "Вигляд", words: ["density", id]) {
                Prefs.update("look") { $0.look.density = id }
            })
        }
        for f in Feature.allCases {
            let on = Prefs.on(f)
            add(PaletteAction(id: "feature.\(f.rawValue)", title: "\(on ? "Вимкнути" : "Увімкнути") фішку: \(f.title)", group: "Вигляд",
                              words: ["feature", f.rawValue, on ? "off" : "on"]) { Prefs.set(f, !on) })
        }
        // Repeat the last file action on what is selected now.
        if !sel.isEmpty, let l = last, let a = out.first(where: { $0.id == l }) {
            out.insert(PaletteAction(id: "repeat", title: "Повторити: \(a.title)", group: "Повторити", key: a.key, words: ["repeat", "again"], context: true, run: a.run), at: 0)
        }
        return out
    }
}

// MARK: - the floating box

/// ⌘K: a field and the list, over the panes. ↑↓, ↵ run, ⌘↵ the alternative, Esc close.
final class PaletteController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    enum Row { case action(PaletteAction), folder(JumpHit), ask(String) }

    let panel = Fill(T.panel)
    let field = NSTextField()
    let table = NSTableView()
    private let foot = label("", T.ui(11.5), T.muted)
    private(set) var rows: [Row] = []
    private var actions: [PaletteAction] = []
    private var context = PaletteContext(acts: [], pane: nil, selection: [])
    private var monitor: Any?
    /// Fresh context each time the palette opens (the selection at that moment).
    var makeContext: (() -> PaletteContext)?
    var openFolder: ((URL, Bool) -> Void)?
    var ask: ((String) -> Void)?
    var say: ((String) -> Void)?
    var volumes: () -> [Volume] = { [] }
    var folderSearch = true

    override init() {
        super.init()
        build()
    }

    private func build() {
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 12
        panel.layer?.borderWidth = 1
        panel.layer?.borderColor = T.border.cgColor
        panel.shadow = { let s = NSShadow(); s.shadowBlurRadius = 30; s.shadowColor = NSColor(white: 0, alpha: 0.7); s.shadowOffset = NSSize(width: 0, height: -10); return s }()
        panel.isHidden = true
        panel.setAccessibilityElement(true)
        panel.setAccessibilityRole(.group)
        panel.setAccessibilityLabel("Палітра дій")
        let icon = symbol("command", 13, T.accent)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = T.ui(15)
        field.textColor = T.fg
        field.placeholderAttributedString = NSAttributedString(string: "Що зробити? Кілька літер: jpg, вийм, нова тека…", attributes: [.foregroundColor: T.muted, .font: T.ui(15)])
        field.delegate = self
        field.setAccessibilityLabel("Палітра дій: що зробити")
        let line = Fill(T.line)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 34
        table.intercellSpacing = .zero
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.addTableColumn(NSTableColumn(identifier: .init("p")))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel("Дії")
        scroll.documentView = table
        foot.stringValue = "↵ виконати    ⌘↵ у новій вкладці    ↑↓ вибрати    Esc закрити"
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
        context = makeContext?() ?? context
        actions = Palette.build(context)
        field.stringValue = ""
        let wasHidden = panel.isHidden
        panel.isHidden = false
        panel.window?.makeFirstResponder(field)
        refresh()
        // T29: opens from the top edge — scale 0,98→1 and fade on a spring; nothing moves when «Зменшити рух» is on.
        panel.alphaValue = 1
        if wasHidden { Motion.reveal(panel, anchor: CGPoint(x: 0.5, y: 1)) }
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

    /// Ranks the actions for the typed text; folders from ⌘P history after them; the assistant last.
    func refresh() {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces)
        let recent = Palette.recent
        let items = actions.map { a in
            PalItem(id: a.id, title: a.title, group: a.group, words: a.words, context: a.context, recent: recent.firstIndex(of: a.id).map { UInt32($0) })
        }
        let byId = Dictionary(actions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        rows = Core.paletteRank(items, q, limit: q.isEmpty ? 400 : 40).compactMap { byId[$0.id].map(Row.action) }
        if !q.isEmpty {
            if folderSearch { rows += (Core.navJump(q, limit: 5, volumes: volumes())?.hits ?? []).map(Row.folder) }
            rows.append(.ask(q))
        }
        table.reloadData()
        if !rows.isEmpty { select(0) }
    }

    func controlTextDidChange(_ n: Notification) { refresh() }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            pick(alt: NSEvent.modifierFlags.contains(.command)); return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        default: return false
        }
    }

    private func move(_ d: Int) {
        guard !rows.isEmpty else { return }
        select(min(max(table.selectedRow + d, 0), rows.count - 1))
    }

    private func select(_ r: Int) {
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
        // VoiceOver hears the row while focus stays in the field.
        if NSWorkspace.shared.isVoiceOverEnabled, let w = panel.window {
            NSAccessibility.post(element: w, notification: .announcementRequested,
                                 userInfo: [.announcement: speech(rows[r]), .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    @objc private func clicked() { if table.clickedRow >= 0 { pick(alt: NSEvent.modifierFlags.contains(.command), row: table.clickedRow) } }

    /// Runs the chosen row. The palette goes away first, so a sheet it opens lands on a clean window.
    func pick(alt: Bool, row: Int? = nil) {
        let r = row ?? table.selectedRow
        guard rows.indices.contains(r) else { NSSound.beep(); return }
        switch rows[r] {
        case .action(let a):
            hide()
            Palette.used(a, selection: context.selection)
            if alt, let x = a.alt { x() } else { a.run() }
        case .folder(let h):
            guard h.state == "here" else {
                say?("«\(h.name)» на диску \(h.volume.isEmpty ? "якого нема" : h.volume), а він у шухляді — підключи його, і тека відкриється")
                NSSound.beep()
                return
            }
            hide()
            openFolder?(URL(fileURLWithPath: h.path), alt)
        case .ask(let q):
            hide()
            ask?(q)
        }
    }

    func speech(_ row: Row) -> String {
        switch row {
        case .action(let a): return "\(a.title), група \(a.group)" + (a.key.isEmpty ? "" : ", клавіша \(a.key)")
        case .folder(let h): return "Перейти до теки \(h.name)" + (h.state == "here" ? "" : ", у шухляді")
        case .ask(let q): return askTitle(q)
        }
    }

    func askTitle(_ q: String) -> String { Prefs.on(.assistant) ? "Запитати помічника: «\(q)»" : "Шукати «\(q)» на всіх дисках" }

    /// For selftest and snapshots: the list for a query, as (id, title, group).
    func results(for q: String) -> [(String, String, String)] {
        field.stringValue = q
        refresh()
        return rows.map {
            switch $0 {
            case .action(let a): return (a.id, a.title, a.group)
            case .folder(let h): return ("folder.\(h.path)", h.name, "Перейти")
            case .ask(let q): return ("ask", askTitle(q), "Помічник")
            }
        }
    }

    /// For selftest: rebuild the actions from a context without showing anything.
    func load(_ c: PaletteContext) { context = c; actions = Palette.build(c) }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HitRow() }
    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let v = (tableView.makeView(withIdentifier: .init("pal"), owner: self) as? PaletteCell) ?? PaletteCell()
        v.identifier = .init("pal")
        let prevGroup: String? = row > 0 ? group(rows[row - 1]) : nil
        v.set(rows[row], title: title(rows[row]), showGroup: group(rows[row]) != prevGroup, speech: speech(rows[row]))
        return v
    }

    private func group(_ r: Row) -> String {
        switch r {
        case .action(let a): return a.group
        case .folder: return "Перейти"
        case .ask: return "Помічник"
        }
    }
    private func title(_ r: Row) -> String {
        switch r {
        case .action(let a): return a.title
        case .folder(let h): return h.name
        case .ask(let q): return askTitle(q)
        }
    }
}

final class PaletteCell: NSView {
    private let icon = symbol("circle", 13, T.fg2)
    private let name = label("", T.ui(13), T.fg)
    private let sub = label("", T.ui(11.5), T.muted)
    private let group = label("", T.ui(11.5), T.muted)
    private let key = label("", T.digits(11.5), T.fg2)

    init() {
        super.init(frame: .zero)
        group.alignment = .right
        key.alignment = .right
        sub.lineBreakMode = .byTruncatingHead
        [icon, name, sub, group, key].forEach(addSubview)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), name.centerYAnchor.constraint(equalTo: centerYAnchor),
            sub.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 8), sub.centerYAnchor.constraint(equalTo: centerYAnchor),
            sub.trailingAnchor.constraint(lessThanOrEqualTo: group.leadingAnchor, constant: -10),
            name.trailingAnchor.constraint(lessThanOrEqualTo: group.leadingAnchor, constant: -10),
            group.trailingAnchor.constraint(equalTo: key.leadingAnchor, constant: -12), group.centerYAnchor.constraint(equalTo: centerYAnchor),
            key.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), key.centerYAnchor.constraint(equalTo: centerYAnchor),
            key.widthAnchor.constraint(equalToConstant: 64),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ r: PaletteController.Row, title: String, showGroup: Bool, speech: String) {
        name.stringValue = title
        sub.stringValue = ""
        key.stringValue = ""
        name.textColor = T.fg
        switch r {
        case .action(let a):
            icon.image = NSImage(systemSymbolName: Palette.icons[a.group] ?? "circle", accessibilityDescription: nil)
            group.stringValue = a.group
            key.stringValue = a.key
            icon.contentTintColor = a.context ? T.accent : T.fg2
        case .folder(let h):
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            icon.contentTintColor = h.state == "here" ? T.fg2 : T.off
            sub.stringValue = Nav.tilde((h.path as NSString).deletingLastPathComponent) + (h.state == "here" ? "" : " · у шухляді")
            group.stringValue = "Перейти"
            name.textColor = h.state == "here" ? T.fg : T.muted
        case .ask:
            icon.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            icon.contentTintColor = T.accent
            group.stringValue = Prefs.on(.assistant) ? "Помічник" : "Пошук"
        }
        group.textColor = showGroup ? T.fg2 : T.muted
        toolTip = speech
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
        setAccessibilityLabel(speech)
    }
}

// MARK: - selftest and snapshot

/// `--selftest` (T17): the registry is complete, a switched-off feature is gone, ranking through the bridge, and
/// several safe actions run through the palette on a throwaway folder (sort by size, zip, repeat on a new file).
func paletteSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T17")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    Prefs.load(dir.appendingPathComponent("settings.json").path)
    let recentWas = Palette.recent, lastWas = Palette.last
    defer { Palette.recent = recentWas; Palette.last = lastWas }
    Palette.recent = []; Palette.last = nil

    // 1. Every registry action has a title and a known group; ids unique.
    let acts = Actions.all(nil).filter { !$0.isSeparator }
    let lost = acts.filter { $0.title.isEmpty || !Palette.groups.contains(Palette.group(for: $0.id)) }.map(\.id)
    let dupIds = Dictionary(grouping: acts, by: \.id).filter { $0.value.count > 1 }.map(\.key)
    let f1 = dir.appendingPathComponent("кадр.png"), f2 = dir.appendingPathComponent("звіт.txt"), big = dir.appendingPathComponent("великий.bin")
    let img = NSImage(size: NSSize(width: 8, height: 8)); img.lockFocus(); T.accent.setFill(); NSRect(x: 0, y: 0, width: 8, height: 8).fill(); img.unlockFocus()
    try? img.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])?.write(to: f1)
    fm.createFile(atPath: f2.path, contents: Data("привіт".utf8))
    fm.createFile(atPath: big.path, contents: Data(repeating: 1, count: 300_000))
    let pane = Pane(start: dir)
    func ctx(_ sel: [URL]) -> PaletteContext {
        var c = PaletteContext(acts: Actions.all(nil), pane: pane, selection: sel)
        c.convert = { urls, o in _ = try? Core.convert(urls.map(\.path), o) }
        return c
    }
    let all = Palette.build(ctx([f1]))
    let built = all.filter { !Palette.groups.contains($0.group) || $0.title.isEmpty }.map(\.id)
    check("палітра: кожна дія реєстру має назву й групу", lost.isEmpty && dupIds.isEmpty && built.isEmpty && acts.count > 40,
          "дій у реєстрі \(acts.count), у палітрі \(all.count); без групи \(lost + built), повтори \(dupIds)")

    // 2. Ranking through the bridge: HEIC/PNG selected → conversions on top; layout and synonyms.
    let pc = PaletteController()
    pc.folderSearch = false
    pc.load(ctx([f1]))
    let top = pc.results(for: "").first?.0 ?? ""
    let jpg = pc.results(for: "джпг").first?.0 ?? ""
    let layout = pc.results(for: "yjdf ntrf").first?.0 ?? ""   // «нова тека» in the English layout
    let none = pc.results(for: "щосьзовсімдивне")
    check("палітра: контекст першим, розкладка, синоніми, нема збігу → помічник", top.hasPrefix("convert.") && jpg == "convert.jpg" && layout == "file.newFolder"
          && none.count == 1 && none[0].0 == "ask",
          "порожньо → \(top), «джпг» → \(jpg), «yjdf ntrf» → \(layout), дивне → \(none.map(\.0))")

    // 3. A switched-off feature is nowhere in the palette; its switch is.
    Prefs.set(.convert, false); Prefs.set(.dupes, false)
    pc.load(ctx([f1]))
    let offIds = Set(pc.results(for: "").map(\.0))
    let gone = !offIds.contains { $0.hasPrefix("convert.") } && !offIds.contains("tool.dupes") && offIds.contains("feature.dupes")
    let sw = pc.results(for: "увімкнути дублікати").first?.0
    Prefs.set(.convert, true); Prefs.set(.dupes, true)
    check("палітра: вимкнена фішка не показується", gone && sw == "feature.dupes", "дублікати \(offIds.contains("tool.dupes") ? "є" : "нема"), перемикач \(sw ?? "—")")

    // 4. Safe actions run through the palette: big files first, zip, then «Повторити» on another file.
    pane.select(paths: [f2.path])
    pc.load(ctx([f2]))
    func run(_ q: String) -> String? {
        let r = pc.results(for: q)
        guard let first = r.first else { return nil }
        pc.pick(alt: false, row: 0)
        return first.0
    }
    let sorted = run("великі файли")
    let firstNow = pane.entries.first?.name
    let zipped = run("zip")
    func waitFile(_ u: URL) -> Bool { let until = Date().addingTimeInterval(15); while !fm.fileExists(atPath: u.path), Date() < until { usleep(30_000) }; return fm.fileExists(atPath: u.path) }
    let z1 = waitFile(dir.appendingPathComponent("звіт.txt.zip"))
    pane.load()
    pane.select(paths: [f1.path])
    pc.load(ctx([f1]))
    let rep = pc.results(for: "").first
    pc.pick(alt: false, row: 0)
    let z2 = waitFile(dir.appendingPathComponent("кадр.png.zip"))
    let rec = Palette.recent.first
    check("палітра: виконання через палітру (великі файли, zip, повторити)", sorted == "find.big" && firstNow == "великий.bin" && zipped == "archive.zip" && z1
          && rep?.0 == "repeat" && rep?.1 == "Повторити: Стиснути в zip" && z2 && rec == "archive.zip",
          "\(sorted ?? "—") → перший \(firstNow ?? "—"); \(zipped ?? "—") → \(z1 ? "звіт.txt.zip" : "нема"); \(rep?.1 ?? "—") → \(z2 ? "кадр.png.zip" : "нема")")
}

/// `Rustlift --snapshot-palette out.png`: the palette with a test selection, drawn without clicks.
func paletteSnapshot(to out: String, query: String = "") {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("rustlift-palsnap-\(getpid())/Зйомка")
    defer { try? fm.removeItem(at: dir.deletingLastPathComponent()) }
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let heic = dir.appendingPathComponent("IMG_0412.HEIC")
    fm.createFile(atPath: heic.path, contents: Data("x".utf8))
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    Prefs.load(dir.deletingLastPathComponent().appendingPathComponent("settings.json").path)
    let recentWas = Palette.recent, lastWas = Palette.last
    defer { Palette.recent = recentWas; Palette.last = lastWas }
    Palette.recent = ["file.newFolder"]; Palette.last = nil
    let pc = PaletteController()
    pc.folderSearch = false
    pc.load(PaletteContext(acts: Actions.all(nil), pane: Pane(start: dir), selection: [heic]))
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 430), styleMask: [.borderless], backing: .buffered, defer: false)
    let root = Fill(T.bg)
    w.contentView = root
    root.addSubview(pc.panel)
    pc.panel.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([pc.panel.topAnchor.constraint(equalTo: root.topAnchor), pc.panel.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                                 pc.panel.leadingAnchor.constraint(equalTo: root.leadingAnchor), pc.panel.trailingAnchor.constraint(equalTo: root.trailingAnchor)])
    pc.panel.isHidden = false
    _ = pc.results(for: query)
    root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
    guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return }
    root.cacheDisplay(in: root.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
}

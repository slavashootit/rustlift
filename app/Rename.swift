// Batch rename and the Windows name fix (T11). The core builds the "було → стане" preview and runs the pairs
// all-or-nothing (rename.rs); this file is the sheet, the report and the actions. Every action is registered in
// `Rename.actions(for:in:)`, so the context menu, the File menu and the ⌘K palette (T17) share it.
import AppKit

struct RenameSpec: Codable, Equatable {
    var mode = "template"
    var template = "{назва}"
    var start = 1
    var step = 1
    var date_fmt = "%Y-%m-%d"
    var time_fmt = "%H-%M-%S"
    var find = ""
    var replace = ""
    var regex = false
    var match_case = false
    var `case` = "lower"
    var spaces = "underscore"
    var order = "given"
}

struct RenameRow: Decodable { let path: String; let old: String; let new: String; let error: String? }
struct RenamePreview: Decodable { let rows: [RenameRow]; let changed: Int; let conflicts: Int }
struct WinIssue: Decodable { let path: String; let old: String; let new: String; let problems: [String]; let warn: String?; let depth: Int }
struct WinScan: Decodable { let issues: [WinIssue]; let scanned: Int; let problems: Int }

extension Core {
    private static func enc<T: Encodable>(_ v: T) -> String { String(data: (try? JSONEncoder().encode(v)) ?? Data("{}".utf8), encoding: .utf8)! }

    static func renamePreview(_ paths: [String], _ s: RenameSpec) throws -> RenamePreview {
        try callPublic(rl_rename_preview(enc(paths), enc(s)), RenamePreview.self)
    }
    static func renameApply(_ paths: [String], _ s: RenameSpec) throws -> [[String]] {
        try callPublic(rl_rename_apply(enc(paths), enc(s)), [[String]].self)
    }
    /// Ready pairs, all-or-nothing (⌘Z).
    static func renamePairs(_ pairs: [[String]]) throws {
        _ = try callPublic(rl_rename_pairs(enc(pairs)), Int.self)
    }
    static func winScan(_ paths: [String]) throws -> WinScan { try callPublic(rl_winfix_scan(enc(paths)), WinScan.self) }
    static func winApply(_ paths: [String]) throws -> [[String]] { try callPublic(rl_winfix_apply(enc(paths)), [[String]].self) }
}

enum Rename {
    private static var app: AppDelegate? { NSApp.delegate as? AppDelegate }
    private static var sheet: BatchRenameSheet?

    /// Actions for the selection (or, with nothing selected, the pane's folder). Menu and ⌘K palette share them.
    static func actions(for urls: [URL], in pane: Pane) -> [Archive.Action] {
        guard pane.archive == nil else { return [] }
        var out: [Archive.Action] = []
        if !urls.isEmpty {
            out.append(Archive.Action(id: "rename.batch", title: "Перейменувати пачкою…", key: "⌘⇧R") { batch(pane) })
        }
        out.append(Archive.Action(id: "rename.windows", title: "Полікувати назви для Windows…", key: "") { windowsFix(pane) })
        return out
    }

    static func menuItems(for urls: [URL], in pane: Pane) -> [NSMenuItem] {
        actions(for: urls, in: pane).map { a in
            let i = keyedItem(a.title, a.key, action: a.run)
            i.identifier = NSUserInterfaceItemIdentifier(a.id)
            return i
        }
    }

    // MARK: batch

    static func batch(_ pane: Pane) {
        if pane.archive != nil { app?.showError(Archive.readOnly); return }
        let sel = pane.selectedEntries()
        guard !sel.isEmpty, let window = pane.window else { NSSound.beep(); return }
        let s = BatchRenameSheet(paths: sel.map(\.path))
        sheet = s
        s.onDone = { pairs in
            sheet = nil
            guard let pairs, !pairs.isEmpty else { return }
            app?.recordRenames(pairs)
            pane.load()
            pane.select(paths: Set(pairs.map { $0[1] }))
            app?.noteStatus("Перейменовано: \(pairs.count). ⌘Z — повернути всю пачку")
        }
        window.beginSheet(s.window)
        DispatchQueue.main.async { s.tableView.sizeLastColumnToFit() }
    }

    // MARK: Windows

    static func windowsFix(_ pane: Pane) {
        if pane.archive != nil { app?.showError(Archive.readOnly); return }
        let sel = pane.selectedEntries()
        // Nothing selected → everything in the folder (the folder itself keeps its name).
        let paths = sel.isEmpty ? pane.entries.map(\.path) : sel.map(\.path)
        guard !paths.isEmpty, let window = pane.window else { NSSound.beep(); return }
        app?.noteStatus("Перевіряю назви…")
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Core.winScan(paths) }
            DispatchQueue.main.async {
                switch r {
                case .failure(let e): app?.showError(e.localizedDescription)
                case .success(let scan): report(scan, paths: paths, pane: pane, in: window)
                }
            }
        }
    }

    private static func report(_ scan: WinScan, paths: [String], pane: Pane, in window: NSWindow) {
        let fixes = scan.issues.filter { $0.new != $0.old }
        let warns = scan.issues.filter { $0.warn != nil }
        let a = NSAlert()
        if scan.issues.isEmpty {
            app?.noteStatus("Назви в порядку для Windows: перевірено \(scan.scanned)")
            a.messageText = "Назви в порядку"
            a.informativeText = "Перевірено \(scan.scanned) \(Convert.plural(scan.scanned)) і тек — Windows відкриє все як є."
            a.beginSheetModal(for: window)
            return
        }
        a.messageText = "Знайдено \(scan.problems + warns.count) \(problems(scan.problems + warns.count)) у \(scan.issues.count) \(names(scan.issues.count))"
        var info = "Перевірено \(scan.scanned). "
        info += fixes.isEmpty ? "Самі назви виправляти не треба." : "Виправлю \(fixes.count): від найглибших тек до верхніх, нічого не перезаписується, ⌘Z повертає все."
        if !warns.isEmpty { info += "\n\(warns.count) — лише попередження: задовгий шлях через теки вище, їх варто скоротити вручну." }
        a.informativeText = info
        if fixes.isEmpty {
            a.addButton(withTitle: "Зрозуміло")
        } else {
            a.addButton(withTitle: "Виправити")
            a.addButton(withTitle: "Скасувати")
        }
        let root = commonFolder(paths)
        let rows = scan.issues.map { i -> RowsTable.Row in
            let rel = i.path.hasPrefix(root + "/") ? String(i.path.dropFirst(root.count + 1)) : i.path
            let what = (i.problems + [i.warn].compactMap { $0 }).joined(separator: "; ")
            return RowsTable.Row(cells: [rel, i.new == i.old ? "—" : i.new, what], bad: i.warn != nil && i.new == i.old)
        }
        let t = RowsTable(columns: [("Де", 260), ("Стане", 200), ("Що не так", 260)], rows: rows)
        t.scroll.frame = NSRect(x: 0, y: 0, width: 740, height: min(360, CGFloat(rows.count) * 22 + 30))
        a.accessoryView = t.scroll
        a.beginSheetModal(for: window) { r in
            withExtendedLifetime(t) {}
            guard !fixes.isEmpty, r == .alertFirstButtonReturn else { return }
            do {
                let pairs = try Core.winApply(paths)
                app?.recordRenames(pairs)
                pane.load()
                app?.noteStatus("Полікувано назв: \(pairs.count). ⌘Z — повернути")
            } catch { app?.showError(error.localizedDescription) }
        }
    }

    private static func commonFolder(_ paths: [String]) -> String {
        guard let f = paths.first else { return "" }
        return (f as NSString).deletingLastPathComponent
    }

    static func problems(_ n: Int) -> String {
        let (d, h) = (n % 10, n % 100)
        if d == 1 && h != 11 { return "проблему" }
        if (2...4).contains(d) && !(12...14).contains(h) { return "проблеми" }
        return "проблем"
    }

    static func names(_ n: Int) -> String {
        let (d, h) = (n % 10, n % 100)
        if d == 1 && h != 11 { return "назві" }
        return "назвах"
    }
}

// MARK: - the sheet

final class BatchRenameSheet: NSObject, NSComboBoxDelegate, NSTextFieldDelegate {
    let window: NSPanel
    let paths: [String]
    var onDone: (([[String]]?) -> Void)?
    private(set) var spec: RenameSpec
    private(set) var preview: RenamePreview?
    private var generation = 0

    let modes = NSSegmentedControl(labels: ["Шаблон", "Замінити", "Регістр", "Пробіли", "Латиниця"], trackingMode: .selectOne, target: nil, action: nil)

    let template = NSComboBox()
    let tokens = NSPopUpButton(frame: .zero, pullsDown: true)
    let start = NSTextField(string: "1")
    let step = NSTextField(string: "1")
    let dateFmt = NSPopUpButton()
    let timeFmt = NSPopUpButton()
    let order = NSPopUpButton()
    let find = NSTextField(string: "")
    let replace = NSTextField(string: "")
    let regex = checkBox("Регулярний вираз ($1, $2 — групи)")
    let matchCase = checkBox("З урахуванням регістру")
    let casePick = NSPopUpButton()
    let spacesPick = NSPopUpButton()
    let summary = label("", T.ui(11.5), T.fg2)
    let ok = NSButton(title: "Перейменувати", target: nil, action: nil)
    let cancel = NSButton(title: "Скасувати", target: nil, action: nil)
    private var boxes: [NSView] = []
    private let table: RowsTable
    var tableView: NSTableView { table.table }

    static let dates: [(String, String)] = [("2026-12-04", "%Y-%m-%d"), ("20261204", "%Y%m%d"), ("04.12.2026", "%d.%m.%Y"), ("2026-12", "%Y-%m")]
    static let times: [(String, String)] = [("14-30-05", "%H-%M-%S"), ("143005", "%H%M%S"), ("14.30", "%H.%M")]
    static let cases: [(String, String)] = [("усі малі", "lower"), ("УСІ ВЕЛИКІ", "upper"), ("Кожне Слово З Великої", "title"), ("Як у реченні", "sentence")]
    static let spacesModes: [(String, String)] = [("пробіли → _", "underscore"), ("пробіли → -", "dash"), ("прибрати пробіли", "remove"), ("стиснути подвійні й обрізати краї", "collapse")]
    static let tokenList: [(String, String)] = [
        ("{назва} — стара назва", "{назва}"), ("{№} — номер", "{№}"), ("{№:3} — номер з нулями (001)", "{№:3}"),
        ("{дата} — дата зйомки чи зміни", "{дата}"), ("{час} — час зйомки чи зміни", "{час}"), ("{розш} — розширення", "{розш}"),
        ("{тека} — назва теки", "{тека}"), ("{проєкт} — проєкт файлу", "{проєкт}"),
        ("{розмір відео} — 3840x2160", "{розмір відео}"), ("{тривалість} — 1m05s", "{тривалість}"),
    ]
    static let modeIds = ["template", "replace", "case", "spaces", "translit"]

    init(paths: [String]) {
        self.paths = paths
        spec = Self.remembered()
        table = RowsTable(columns: [("Було", 260), ("Стане", 260), ("", 180)], rows: [])
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 780, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Перейменувати пачкою"
        window.minSize = NSSize(width: 640, height: 460)
        build()
        load(spec)
        refresh()
    }

    // MARK: remembered

    static func remembered() -> RenameSpec {
        guard let d = UserDefaults.standard.data(forKey: "renameSpec"), let s = try? JSONDecoder().decode(RenameSpec.self, from: d) else { return RenameSpec() }
        return s
    }
    static var templates: [String] { UserDefaults.standard.stringArray(forKey: "renameTemplates") ?? ["{назва}_{№:3}", "{дата}_{назва}", "{проєкт}_{дата}_{№:2}"] }
    private func remember() {
        if let d = try? JSONEncoder().encode(spec) { UserDefaults.standard.set(d, forKey: "renameSpec") }
        if spec.mode == "template" {
            var t = Self.templates.filter { $0 != spec.template }
            t.insert(spec.template, at: 0)
            UserDefaults.standard.set(Array(t.prefix(10)), forKey: "renameTemplates")
        }
    }

    // MARK: layout

    private func build() {
        let v = Fill(T.bg)
        window.contentView = v
        window.backgroundColor = T.bg
        let title = label(paths.count == 1 ? "Перейменувати «\((paths[0] as NSString).lastPathComponent)»" : "Перейменувати \(paths.count) \(Convert.plural(paths.count))", T.ui(15, .semibold))
        modes.target = self; modes.action = #selector(changed); calmSegments(modes)

        template.addItems(withObjectValues: Self.templates)
        template.completes = false
        template.delegate = self
        template.font = T.mono(13)
        template.setAccessibilityLabel("Шаблон назви")
        tokens.addItem(withTitle: "Вставити ▾")
        Self.tokenList.forEach { tokens.addItem(withTitle: $0.0) }
        tokens.target = self; tokens.action = #selector(insertToken)
        for f in [start, step] {
            f.delegate = self
            f.alignment = .right
            f.widthAnchor.constraint(equalToConstant: 56).isActive = true
        }
        dateFmt.addItems(withTitles: Self.dates.map(\.0)); dateFmt.target = self; dateFmt.action = #selector(changed)
        timeFmt.addItems(withTitles: Self.times.map(\.0)); timeFmt.target = self; timeFmt.action = #selector(changed)
        order.addItems(withTitles: ["як у панелі", "за датою зйомки"]); order.target = self; order.action = #selector(changed)
        let tRow1 = NSStackView(views: [template, tokens])
        template.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true
        let tRow2 = NSStackView(views: [cap("№ з"), start, cap("крок"), step, cap("  дата"), dateFmt, cap("час"), timeFmt])
        let tRow3 = NSStackView(views: [cap("Нумерувати"), order, label("Розширення лишається, якщо в шаблоні нема {розш}.", T.ui(11.5), T.muted)])
        let tBox = vstack([tRow1, tRow2, tRow3])

        for f in [find, replace] { f.delegate = self; f.font = T.mono(13); f.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        find.placeholderString = "що знайти"
        replace.placeholderString = "на що замінити"
        for b in [regex, matchCase] { b.target = self; b.action = #selector(changed) }
        let rBox = vstack([NSStackView(views: [cap("Знайти"), find, cap("на"), replace]), NSStackView(views: [regex, matchCase])])

        casePick.addItems(withTitles: Self.cases.map(\.0)); casePick.target = self; casePick.action = #selector(changed)
        let cBox = vstack([NSStackView(views: [cap("Регістр"), casePick])])
        spacesPick.addItems(withTitles: Self.spacesModes.map(\.0)); spacesPick.target = self; spacesPick.action = #selector(changed)
        let sBox = vstack([NSStackView(views: [cap("Пробіли"), spacesPick])])
        let lBox = vstack([label("Українська → латиниця за офіційною транслітерацією (постанова КМУ № 55, 2010): Київ → Kyiv, Згорани → Zghorany, Юрій → Yurii.", T.ui(11.5), T.fg2)])
        boxes = [tBox, rBox, cBox, sBox, lBox]

        ok.bezelStyle = .rounded; ok.keyEquivalent = "\r"; ok.target = self; ok.action = #selector(apply)
        cancel.bezelStyle = .rounded; cancel.keyEquivalent = "\u{1b}"; cancel.target = self; cancel.action = #selector(close)
        let modeArea = NSStackView(views: boxes)
        modeArea.orientation = .vertical
        modeArea.alignment = .leading
        let bottom = NSStackView(views: [summary, NSView(), cancel, ok])
        let all = NSStackView(views: [title, modes, modeArea, table.scroll, bottom])
        all.orientation = .vertical
        all.alignment = .leading
        all.spacing = 12
        all.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        all.translatesAutoresizingMaskIntoConstraints = false
        all.setHuggingPriority(.defaultLow, for: .vertical)
        v.addSubview(all)
        NSLayoutConstraint.activate([
            all.leadingAnchor.constraint(equalTo: v.leadingAnchor), all.trailingAnchor.constraint(equalTo: v.trailingAnchor),
            all.topAnchor.constraint(equalTo: v.topAnchor), all.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            table.scroll.leadingAnchor.constraint(equalTo: all.leadingAnchor, constant: 20),
            table.scroll.trailingAnchor.constraint(equalTo: all.trailingAnchor, constant: -20),
            bottom.leadingAnchor.constraint(equalTo: all.leadingAnchor, constant: 20),
            bottom.trailingAnchor.constraint(equalTo: all.trailingAnchor, constant: -20),
        ])
        table.scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        table.scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
    }

    private func cap(_ s: String) -> NSTextField { label(s, T.ui(13), T.fg2) }
    private func vstack(_ v: [NSView]) -> NSStackView {
        let s = NSStackView(views: v); s.orientation = .vertical; s.alignment = .leading; s.spacing = 8; return s
    }

    private func load(_ s: RenameSpec) {
        modes.selectedSegment = max(0, Self.modeIds.firstIndex(of: s.mode) ?? 0)
        template.stringValue = s.template
        start.stringValue = String(s.start); step.stringValue = String(s.step)
        dateFmt.selectItem(at: max(0, Self.dates.firstIndex { $0.1 == s.date_fmt } ?? 0))
        timeFmt.selectItem(at: max(0, Self.times.firstIndex { $0.1 == s.time_fmt } ?? 0))
        order.selectItem(at: s.order == "shot" ? 1 : 0)
        find.stringValue = s.find; replace.stringValue = s.replace
        regex.state = s.regex ? .on : .off; matchCase.state = s.match_case ? .on : .off
        casePick.selectItem(at: max(0, Self.cases.firstIndex { $0.1 == s.case } ?? 0))
        spacesPick.selectItem(at: max(0, Self.spacesModes.firstIndex { $0.1 == s.spaces } ?? 0))
        showMode()
    }

    private func read() -> RenameSpec {
        var s = RenameSpec()
        s.mode = Self.modeIds[max(0, modes.selectedSegment)]
        s.template = template.stringValue
        s.start = Int(start.stringValue.trimmingCharacters(in: .whitespaces)) ?? 1
        s.step = Int(step.stringValue.trimmingCharacters(in: .whitespaces)) ?? 1
        s.date_fmt = Self.dates[max(0, dateFmt.indexOfSelectedItem)].1
        s.time_fmt = Self.times[max(0, timeFmt.indexOfSelectedItem)].1
        s.order = order.indexOfSelectedItem == 1 ? "shot" : "given"
        s.find = find.stringValue; s.replace = replace.stringValue
        s.regex = regex.state == .on; s.match_case = matchCase.state == .on
        s.case = Self.cases[max(0, casePick.indexOfSelectedItem)].1
        s.spaces = Self.spacesModes[max(0, spacesPick.indexOfSelectedItem)].1
        return s
    }

    private func showMode() {
        for (i, b) in boxes.enumerated() { b.isHidden = i != modes.selectedSegment }
    }

    // MARK: live

    func controlTextDidChange(_ n: Notification) { changed() }
    func comboBoxSelectionDidChange(_ n: Notification) { DispatchQueue.main.async { self.changed() } }

    @objc func changed() { showMode(); refresh() }

    @objc private func insertToken() {
        let i = tokens.indexOfSelectedItem
        guard i > 0 else { return }
        let tok = Self.tokenList[i - 1].1
        window.makeFirstResponder(template)
        if let ed = template.currentEditor() {
            ed.replaceCharacters(in: ed.selectedRange, with: tok)
        } else {
            template.stringValue += tok
        }
        changed()
    }

    /// Recomputes the preview off the main thread; only the newest answer is shown.
    func refresh(sync: Bool = false) {
        spec = read()
        generation += 1
        let gen = generation, s = spec, paths = paths
        ok.isEnabled = false
        let work = { () -> Result<RenamePreview, Error> in Result { try Core.renamePreview(paths, s) } }
        if sync { show(work()); return }
        summary.stringValue = "Рахую…"
        DispatchQueue.global(qos: .userInitiated).async {
            let r = work()
            DispatchQueue.main.async { if gen == self.generation { self.show(r) } }
        }
    }

    private func show(_ r: Result<RenamePreview, Error>) {
        switch r {
        case .failure(let e):
            preview = nil
            table.rows = []
            summary.textColor = T.bad
            summary.stringValue = e.localizedDescription
            ok.isEnabled = false
        case .success(let p):
            preview = p
            table.rows = p.rows.map { r in
                RowsTable.Row(cells: [r.old, r.new, r.error ?? (r.new == r.old ? "без змін" : "")], bad: r.error != nil, dim: r.error == nil && r.new == r.old)
            }
            summary.textColor = p.conflicts > 0 ? T.bad : T.fg2
            var t = "Змін: \(p.changed)"
            if p.conflicts > 0 { t += " · конфліктів: \(p.conflicts) — виправ, щоб перейменувати" }
            summary.stringValue = t
            ok.isEnabled = p.conflicts == 0 && p.changed > 0
        }
        table.table.reloadData()
    }

    // MARK: buttons

    @objc private func apply() {
        guard ok.isEnabled else { NSSound.beep(); return }
        do {
            let pairs = try Core.renameApply(paths, spec)
            remember()
            finish(pairs)
        } catch {
            summary.textColor = T.bad
            summary.stringValue = error.localizedDescription
            refresh()
        }
    }

    @objc private func close() { finish(nil) }

    private func finish(_ pairs: [[String]]?) {
        window.sheetParent?.endSheet(window)
        window.orderOut(nil)
        onDone?(pairs)
    }
}

// MARK: - a plain table of text rows

final class RowsTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Row { var cells: [String]; var bad = false; var dim = false }
    let table = NSTableView()
    let scroll = NSScrollView()
    var rows: [Row]

    init(columns: [(String, CGFloat)], rows: [Row]) {
        self.rows = rows
        super.init()
        for (i, (t, w)) in columns.enumerated() {
            let c = NSTableColumn(identifier: .init("c\(i)"))
            c.title = t
            c.width = w
            c.resizingMask = .userResizingMask
            table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 20
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard let col, rows.indices.contains(row), let i = Int(col.identifier.rawValue.dropFirst()) else { return nil }
        let id = NSUserInterfaceItemIdentifier("rows-\(i)")
        let f = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? {
            let l = label("", i == 2 ? T.ui(11.5) : T.mono(11.5))
            l.identifier = id
            if i == 2 { l.lineBreakMode = .byTruncatingTail }
            return l
        }()
        let r = rows[row]
        f.stringValue = i < r.cells.count ? r.cells[i] : ""
        f.toolTip = f.stringValue
        f.textColor = r.bad && i > 0 ? T.bad : (r.dim || i == 2 ? T.muted : (i == 1 ? T.selFg : T.fg))
        return f
    }
}

/// `--selftest`: preview → apply → ⌘Z through the bridge; the Windows fix; the sheet itself without clicks.
func renameSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("перейменування")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let files = ["кадр 1.txt", "кадр 2.txt", "кадр 10.txt"].map { dir.appendingPathComponent($0).path }
    for (i, f) in files.enumerated() { fm.createFile(atPath: f, contents: Data("\(i)".utf8)) }
    var s = RenameSpec()
    s.template = "знімок_{№:2}"
    let listed = { (try? fm.contentsOfDirectory(atPath: dir.path).sorted()) ?? [] }
    var ok = false, detail = ""
    if let p = try? Core.renamePreview(files, s), let pairs = try? Core.renameApply(files, s) {
        let after = listed()
        try? Core.renamePairs(pairs.reversed().map { [$0[1], $0[0]] })
        let back = listed()
        ok = p.rows.map(\.new) == ["знімок_01.txt", "знімок_02.txt", "знімок_03.txt"] && p.changed == 3 && after == ["знімок_01.txt", "знімок_02.txt", "знімок_03.txt"]
            && back == ["кадр 1.txt", "кадр 10.txt", "кадр 2.txt"] && (try? String(contentsOfFile: files[2], encoding: .utf8)) == "2"
        detail = "\(after.joined(separator: ",")) → ⌘Z \(back.joined(separator: ","))"
    }
    check("перейменування пачкою через міст", ok, detail)

    // The Windows fix: «a:b?.txt» → «a_b_.txt», then ⌘Z.
    let win = base.appendingPathComponent("windows")
    try? fm.createDirectory(at: win, withIntermediateDirectories: true)
    fm.createFile(atPath: win.appendingPathComponent("a:b?.txt").path, contents: Data("w".utf8))
    fm.createFile(atPath: win.appendingPathComponent("ok.txt").path, contents: Data("w".utf8))
    let kids = ["a:b?.txt", "ok.txt"].map { win.appendingPathComponent($0).path }
    let scan = try? Core.winScan(kids)
    let pairs = (try? Core.winApply(kids)) ?? []
    let fixed = fm.fileExists(atPath: win.appendingPathComponent("a_b_.txt").path)
    try? Core.renamePairs(pairs.reversed().map { [$0[1], $0[0]] })
    check("лікування назв для Windows через міст", scan?.issues.map(\.new) == ["a_b_.txt"] && fixed && fm.fileExists(atPath: kids[0]),
          "\(scan?.issues.map { "\($0.old) → \($0.new)" }.joined(separator: ", ") ?? "—")")

    // The sheet: live preview, a conflict switches the button off, the mode changes the table.
    let sheet = BatchRenameSheet(paths: files)
    sheet.modes.selectedSegment = 0
    sheet.template.stringValue = "кадр"
    sheet.refresh(sync: true)
    let conflict = !sheet.ok.isEnabled && sheet.preview?.conflicts == 3
    sheet.template.stringValue = "{назва}_{№:3}"
    sheet.start.stringValue = "10"
    sheet.step.stringValue = "10"
    sheet.refresh(sync: true)
    let numbered = sheet.ok.isEnabled && sheet.preview?.rows.map(\.new) == ["кадр 1_010.txt", "кадр 2_020.txt", "кадр 10_030.txt"]
    sheet.modes.selectedSegment = 4
    sheet.changed()
    sheet.refresh(sync: true)
    let latin = sheet.preview?.rows.first?.new == "kadr 1.txt"
    let pane = Pane(start: dir)
    let ids = Rename.actions(for: [URL(fileURLWithPath: files[0])], in: pane).map(\.id)
    check("лист перейменування: наживо, конфлікт вимикає кнопку, режими", conflict && numbered && latin && ids == ["rename.batch", "rename.windows"],
          "конфлікт \(conflict), номери \(numbered), латиниця \(latin), дії \(ids.joined(separator: ","))")
}

/// `Rustlift --snapshot-rename out.png`: the sheet with a test batch (one conflict) drawn into a PNG, no clicks.
func renameSnapshot(to out: String) {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("rustlift-snap-\(getpid())/Зйомка 2026-12-04")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let names = ["IMG_0412.HEIC", "IMG_0413.HEIC", "звіт для клієнта.pdf", "кошторис.xlsx", "Монтаж фінал.mov", "Ч-001.txt"]
    let files = names.map { dir.appendingPathComponent($0).path }
    files.forEach { fm.createFile(atPath: $0, contents: Data("x".utf8)) }
    fm.createFile(atPath: dir.appendingPathComponent("Зйомка 2026-12-04_003.pdf").path, contents: Data("x".utf8))
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let s = BatchRenameSheet(paths: files)
    s.modes.selectedSegment = 0
    s.template.stringValue = "{тека}_{№:3}"
    s.changed()
    s.refresh(sync: true)
    s.window.setFrame(NSRect(x: 0, y: 0, width: 780, height: 600), display: true)
    s.window.contentView?.layoutSubtreeIfNeeded()
    s.tableView.sizeLastColumnToFit()
    s.window.displayIfNeeded()
    if let v = s.window.contentView, let img = NSImage(data: v.dataWithPDF(inside: v.bounds)) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = v.bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: v.bounds)
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    }
    try? fm.removeItem(at: dir.deletingLastPathComponent())
}

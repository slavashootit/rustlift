// Search across every disk: the toolbar field, the results panel and the global hotkey (⌘Space or ⌥Space).
import AppKit
import Carbon.HIToolbox
import Quartz
import UniformTypeIdentifiers

final class SearchField: NSTextField {
    var onFocus: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?() }
        return ok
    }
}

final class SearchController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let box = Hit()
    let field = SearchField()
    let panel = Fill(T.panel)
    private let table = NSTableView()
    private let header = label("", T.ui(11.5), T.muted)
    private let chipsRow = NSStackView()
    private let actionBar = Hit()
    private let actionText = label("", T.ui(13, .semibold), T.onAccent)
    private let hint = label("", T.ui(11.5), T.off)
    private let start = SearchStart()
    private var results = SearchResults(hits: [], total: 0, millis: 0)
    private var plan = Plan()
    private var fromClaude = false
    private var thinking = false
    // T23 — the conversation column.
    let chat = ChatView()
    private var chatW: NSLayoutConstraint!
    private var conv: Conversation?
    /// An instant narrowing shown while typing in a conversation, accepted with ↵.
    private var preview: (text: String, answer: Answer)?
    private var running: Process?
    private var chatOn: Bool { conv != nil }
    private var pending: DispatchWorkItem?
    private let queue = DispatchQueue(label: "rustlift.search", qos: .userInteractive)
    var reveal: ((URL) -> Void)?
    var notify: ((String) -> Void)?
    /// Folder the "collect" action creates its new folder in (the active pane's folder).
    var destination: (() -> URL)?
    /// Creates `folder` inside `destination` and copies or moves `urls` into it.
    var collect: (([URL], String, Core.Kind) -> Void)?
    /// Saves the current search as a smart folder: the text, and Claude's plan when there is one.
    var onSave: ((String, Plan?) -> Void)?
    private let saveBtn = Hit()
    /// T28: «Порядок ▾» and the history clock sit next to «☆ Зберегти».
    private let sortBtn = Hit()
    private let histBtn = Hit()
    private let sortL = label("Порядок ▾", T.ui(11.5, .medium), T.muted)
    /// The order chosen with the button stays for the next requests (until chosen again).
    private var sortOverride = ""
    /// The `#…` drop-down of projects (T8).
    let suggest = ProjectSuggest()
    /// Projects whose chip was clicked away while the request itself names them in words.
    private var excluded: Set<String> = []

    override init() {
        super.init()
        installSpaceKey()
        box.baseColor = T.field
        box.radius = 6
        let icon = symbol("sparkle", 13, T.accent)
        field.placeholderString = "Знайди або попроси: «pdf більше 10 мб»"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = T.ui(13)
        field.textColor = T.fg
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        field.cell?.isScrollable = true
        field.cell?.usesSingleLineMode = true
        field.onFocus = { [weak self] in self?.show() }
        let kbd = label(HotKey.label.replacingOccurrences(of: "Space", with: " Space"), T.digits(11.5), T.muted)
        [icon, field, kbd].forEach(box.addSubview)
        box.onClick = { [weak self] in self?.focus() }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10), icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), field.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            field.trailingAnchor.constraint(equalTo: kbd.leadingAnchor, constant: -8),
            kbd.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10), kbd.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        buildPanel()
    }

    private func buildPanel() {
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 10
        panel.layer?.borderWidth = 1
        panel.layer?.borderColor = T.border.cgColor
        panel.shadow = { let s = NSShadow(); s.shadowBlurRadius = 30; s.shadowColor = NSColor(white: 0, alpha: 0.7); s.shadowOffset = NSSize(width: 0, height: -10); return s }()
        panel.isHidden = true
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 44
        table.intercellSpacing = .zero
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(revealSelected)
        table.action = #selector(clickedRow)
        table.allowsMultipleSelection = true
        let rowMenu = NSMenu()
        rowMenu.delegate = self
        table.menu = rowMenu
        table.addTableColumn(NSTableColumn(identifier: .init("hit")))
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: true)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        scroll.documentView = table
        chipsRow.orientation = .horizontal
        chipsRow.spacing = 6
        chipsRow.translatesAutoresizingMaskIntoConstraints = false
        actionBar.baseColor = T.accent
        actionBar.hoverColor = T.accentHover
        actionBar.radius = 7
        actionBar.onClick = { [weak self] in self?.perform() }
        let enter = label("↵", T.digits(11.5, .semibold), T.onAccent)
        actionText.lineBreakMode = .byTruncatingMiddle
        [actionText, enter].forEach(actionBar.addSubview)
        let top = NSStackView(views: [header, chipsRow])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 8
        top.translatesAutoresizingMaskIntoConstraints = false
        let bottom = NSStackView(views: [actionBar, hint])
        bottom.orientation = .vertical
        bottom.alignment = .leading
        bottom.spacing = 8
        bottom.translatesAutoresizingMaskIntoConstraints = false
        saveBtn.hoverColor = T.hover
        saveBtn.toolTip = "Зберегти як розумну теку (⌘S): з'явиться в боковому меню й щоразу рахуватиметься заново"
        let saveL = label("☆ Зберегти", T.ui(11.5, .medium), T.accent)
        saveBtn.addSubview(saveL)
        saveBtn.onClick = { [weak self] in self?.saveCurrent() }
        suggest.onPick = { [weak self] name in self?.complete(name) }
        sortBtn.hoverColor = T.hover
        sortBtn.toolTip = "Порядок результатів: найкращий збіг, найновіші, найбільші, за назвою"
        sortBtn.setAccessibilityRole(.button); sortBtn.setAccessibilityLabel("Порядок результатів")
        sortBtn.addSubview(sortL)
        sortBtn.onClick = { [weak self] in self?.showSortMenu() }
        histBtn.hoverColor = T.hover
        histBtn.toolTip = "Нещодавні запити"
        histBtn.setAccessibilityRole(.button); histBtn.setAccessibilityLabel("Нещодавні запити")
        let clock = symbol("clock.arrow.circlepath", 12, T.muted)
        histBtn.addSubview(clock)
        histBtn.onClick = { [weak self] in self?.showHistoryMenu() }
        start.isHidden = true
        start.onPick = { [weak self] q in self?.pick(q) }
        [chat, top, scroll, start, bottom, saveBtn, sortBtn, histBtn, suggest].forEach(panel.addSubview)
        NSLayoutConstraint.activate([
            start.topAnchor.constraint(equalTo: scroll.topAnchor), start.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            start.leadingAnchor.constraint(equalTo: scroll.leadingAnchor), start.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
        ])
        chatW = chat.widthAnchor.constraint(equalToConstant: 0)
        chat.isHidden = true
        chat.onSuggestion = { [weak self] s in self?.send(s, model: "haiku") }
        chat.onNew = { [weak self] in self?.endConversation() }
        chat.onHistory = { [weak self] c in self?.open(c) }
        chat.currentId = { [weak self] in self?.conv?.id }
        NSLayoutConstraint.activate([
            chat.leadingAnchor.constraint(equalTo: panel.leadingAnchor), chat.topAnchor.constraint(equalTo: panel.topAnchor),
            chat.bottomAnchor.constraint(equalTo: panel.bottomAnchor), chatW,
        ])
        NSLayoutConstraint.activate([
            suggest.topAnchor.constraint(equalTo: panel.topAnchor, constant: 6), suggest.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 10),
            suggest.widthAnchor.constraint(equalToConstant: 460),
            saveBtn.topAnchor.constraint(equalTo: panel.topAnchor, constant: 6), saveBtn.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -10),
            saveL.leadingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: 7), saveL.trailingAnchor.constraint(equalTo: saveBtn.trailingAnchor, constant: -7),
            saveL.topAnchor.constraint(equalTo: saveBtn.topAnchor, constant: 3), saveL.bottomAnchor.constraint(equalTo: saveBtn.bottomAnchor, constant: -3),
            histBtn.topAnchor.constraint(equalTo: panel.topAnchor, constant: 6), histBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -4),
            histBtn.widthAnchor.constraint(equalToConstant: 26), histBtn.heightAnchor.constraint(equalToConstant: 24),
            clock.centerXAnchor.constraint(equalTo: histBtn.centerXAnchor), clock.centerYAnchor.constraint(equalTo: histBtn.centerYAnchor),
            sortBtn.topAnchor.constraint(equalTo: panel.topAnchor, constant: 6), sortBtn.trailingAnchor.constraint(equalTo: histBtn.leadingAnchor, constant: -4),
            sortL.leadingAnchor.constraint(equalTo: sortBtn.leadingAnchor, constant: 7), sortL.trailingAnchor.constraint(equalTo: sortBtn.trailingAnchor, constant: -7),
            sortL.topAnchor.constraint(equalTo: sortBtn.topAnchor, constant: 3), sortL.bottomAnchor.constraint(equalTo: sortBtn.bottomAnchor, constant: -3),
            top.trailingAnchor.constraint(lessThanOrEqualTo: sortBtn.leadingAnchor, constant: -10),
            top.topAnchor.constraint(equalTo: panel.topAnchor, constant: 10), top.leadingAnchor.constraint(equalTo: chat.trailingAnchor, constant: 14),
            top.trailingAnchor.constraint(lessThanOrEqualTo: panel.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6), scroll.leadingAnchor.constraint(equalTo: chat.trailingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6), scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -8),
            bottom.leadingAnchor.constraint(equalTo: chat.trailingAnchor, constant: 10), bottom.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -10),
            bottom.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -10),
            actionBar.widthAnchor.constraint(equalTo: bottom.widthAnchor), actionBar.heightAnchor.constraint(equalToConstant: 38),
            actionText.leadingAnchor.constraint(equalTo: actionBar.leadingAnchor, constant: 14), actionText.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
            actionText.trailingAnchor.constraint(lessThanOrEqualTo: enter.leadingAnchor, constant: -10),
            enter.trailingAnchor.constraint(equalTo: actionBar.trailingAnchor, constant: -14), enter.centerYAnchor.constraint(equalTo: actionBar.centerYAnchor),
        ])
        hint.stringValue = "↵ показати в панелі    ␣ перегляд    ⌘↵ відкрити    Esc закрити      пиши словами: «договір 1 грудня»  «музика wav»  «великі відео»  «весілля відео»"
    }

    // MARK: Quick Look (Space)

    /// True once the results were browsed (arrows or a click): Space then previews instead of typing a space.
    private(set) var browsing = false
    private var spaceMonitor: Any?

    /// What Quick Look shows while the search panel is open: the selected results that are on a plugged-in disk.
    func previewURLs() -> [URL]? {
        guard !panel.isHidden, !results.hits.isEmpty else { return nil }
        let urls = selectedFiles().urls.filter { !$0.hasDirectoryPath }
        return urls.isEmpty ? nil : urls
    }

    private var quickLookOpen: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    private func reloadQuickLook() { if quickLookOpen { QLPreviewPanel.shared().reloadData() } }

    @objc private func clickedRow() { browsing = true; reloadQuickLook() }

    /// Space over the results toggles Quick Look, as in Finder. While typing a request it stays a space.
    private func installSpaceKey() {
        spaceMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.keyCode == 49, e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  !self.panel.isHidden, let w = self.field.window, w.isKeyWindow else { return e }
            let inTable = w.firstResponder === self.table
            let inField = w.firstResponder === self.field.currentEditor()
            guard self.quickLookOpen || inTable || (inField && self.browsing) else { return e }
            if self.quickLookOpen { QLPreviewPanel.shared().orderOut(nil); return nil }
            guard self.previewURLs() != nil else {
                if let h = self.selected { self.notify?(h.diskHere ? "Цей файл звідси перенесли або видалили." : "Цей файл на диску, який зараз у шухляді: перегляд буде, коли підключиш диск.") }
                return nil
            }
            QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
            return nil
        }
    }

    // MARK: clipboard

    /// Selected results as files; ones on unplugged disks are counted apart.
    func selectedFiles() -> (urls: [URL], offline: Int) {
        guard !panel.isHidden else { return ([], 0) }
        let fm = FileManager.default
        var urls: [URL] = [], off = 0
        for r in table.selectedRowIndexes where r < results.hits.count {
            let p = results.hits[r].path
            if fm.fileExists(atPath: p) { urls.append(URL(fileURLWithPath: p)) } else { off += 1 }
        }
        return (urls, off)
    }

    // MARK: smart folders

    var canSave: Bool { !panel.isHidden && !field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty }

    func saveCurrent() {
        var q = field.stringValue.trimmingCharacters(in: .whitespaces)
        if q.isEmpty, chatOn { q = conv?.title ?? "" } // in a conversation: what is shown, named by its first question
        guard !q.isEmpty else { NSSound.beep(); return }
        remember(q)
        onSave?(q, fromClaude ? plan : nil)
    }

    /// Opens a saved search: its text in the field and fresh results (a saved Claude plan runs without Claude).
    func runSaved(_ text: String, plan saved: Plan?) {
        pending?.cancel()
        field.stringValue = text
        openPanel()
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        if let saved, let a = try? Core.runPlan(saved, limit: 1000) {
            fromClaude = true
            apply(a)
        } else {
            fromClaude = false
            run(text)
        }
    }

    // MARK: show / hide

    func focus() {
        show()
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// T29: the panel opens from under the search field — scale 0,98→1 and fade on a spring.
    private func openPanel() {
        let wasHidden = panel.isHidden
        panel.isHidden = false
        if wasHidden { Motion.reveal(panel, anchor: CGPoint(x: 0.85, y: 1)) }
    }

    func show() {
        openPanel()
        updateHint()
        if chatOn { layoutChat(); return }
        if !field.stringValue.isEmpty { run(field.stringValue) } else { showEmpty() }
    }

    func hide() {
        if !panel.isHidden { Motion.ghostOut(panel, anchor: CGPoint(x: 0.85, y: 1)) }   // T29: closes faster than it opens
        panel.isHidden = true
        if field.window?.firstResponder == field.currentEditor() { field.window?.makeFirstResponder(nil) }
    }

    private func showEmpty() {
        saveBtn.isHidden = true
        sortBtn.isHidden = true
        let st = Core.indexStatus()
        let files = st.reduce(UInt64(0)) { $0 + $1.files }
        var text = "У каталозі \(count(files)) об'єктів на \(st.filter { $0.files > 0 }.count) дисках"
        if let s = st.first(where: \.scanning) { text += ". Індексую \(s.name.isEmpty ? "диск" : s.name): \(count(s.seen))…" }
        header.stringValue = text
        results = SearchResults(hits: [], total: 0, millis: 0)
        plan = Plan()
        excluded = []
        suggest.hide()
        renderPlan()
        table.reloadData()
        start.show(history: history, nothing: false)
    }

    private var history: [String] { UserDefaults.standard.stringArray(forKey: "search.history") ?? [] }

    /// A click on a recent request or an example: it goes into the field and runs.
    private func pick(_ q: String) {
        field.stringValue = q
        fromClaude = false
        run(q)
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: (q as NSString).length, length: 0)
    }

    /// For `--snapshot-search`.
    func snapshot(_ q: String) {
        panel.isHidden = false
        updateHint()
        field.stringValue = q
        if q.isEmpty { showEmpty() } else { run(q) }
    }

    // MARK: query

    func controlTextDidChange(_ n: Notification) {
        let q = field.stringValue
        pending?.cancel()
        browsing = false
        if chatOn { typedInChat(q); return }
        fromClaude = false
        updateSuggest()
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else { showEmpty(); return }
        let item = DispatchWorkItem { [weak self] in self?.run(q) }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: item)
    }

    private func run(_ q: String) {
        let drop = excluded
        let smart = Prefs.on(.assistant)
        queue.async { [weak self] in
            // ШІ-помічник switched off (T15): names only, straight from the catalogs.
            guard var a = smart ? Core.assist(q, limit: 1000) : Answer(plan: Plan(), results: Core.search(q, limit: 1000)) else { return }
            // A project chip clicked away stays away while the words still name it.
            if !drop.isEmpty, a.plan.projects.contains(where: drop.contains) {
                var p = a.plan
                p.projects.removeAll(where: drop.contains)
                p.chips = []
                if let b = try? Core.runPlan(p, limit: 1000) { a = b }
            }
            // The order picked with the button, unless the words themselves asked for one («найбільші відео»).
            if let o = self?.sortOverride, !o.isEmpty, a.plan.sort.isEmpty, smart {
                var p = a.plan
                p.sort = o
                if let b = try? Core.runPlan(p, limit: 1000) { a = b }
            }
            DispatchQueue.main.async {
                guard let self, self.field.stringValue == q, !self.fromClaude else { return }
                self.apply(a)
            }
        }
    }

    // MARK: order and history (T28)

    private func showSortMenu() {
        let m = NSMenu()
        for (title, key) in [("Найкращий збіг", ""), ("Найновіші спершу", "newest"), ("Найстаріші спершу", "oldest"), ("Найбільші спершу", "size"), ("За назвою", "name")] {
            let i = ClosureItem(title: title, key: "") { [weak self] in self?.pickSort(key) }
            i.state = (sortOverride == key) ? .on : .off
            m.addItem(i)
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: sortBtn.bounds.height + 2), in: sortBtn)
    }

    private func pickSort(_ key: String) {
        sortOverride = key
        sortL.stringValue = key.isEmpty ? "Порядок ▾" : "Порядок: " + ["newest": "нові", "oldest": "старі", "size": "великі", "name": "А–Я"][key, default: ""] + " ▾"
        sortL.textColor = key.isEmpty ? T.muted : T.accent
        guard !plan.isSimple || !results.hits.isEmpty, !field.stringValue.isEmpty else { return }
        var p = plan
        p.sort = key
        if let b = try? Core.runPlan(p, limit: 1000) { apply(b) }
    }

    /// Requests the user actually used (a result opened or shown in a pane, a search saved): the last 12.
    private func remember(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !chatOn else { return }
        var h = UserDefaults.standard.stringArray(forKey: "search.history") ?? []
        h.removeAll { $0.lowercased() == t.lowercased() }
        h.insert(t, at: 0)
        UserDefaults.standard.set(Array(h.prefix(12)), forKey: "search.history")
    }

    private func showHistoryMenu() {
        let m = NSMenu()
        let h = UserDefaults.standard.stringArray(forKey: "search.history") ?? []
        if h.isEmpty {
            let i = NSMenuItem(title: "Тут з'являтимуться запити, з яких ти щось відкрив", action: nil, keyEquivalent: "")
            i.isEnabled = false
            m.addItem(i)
        }
        for q in h {
            m.addItem(ClosureItem(title: q, key: "") { [weak self] in
                guard let self else { return }
                self.field.stringValue = q
                self.run(q)
                self.panel.window?.makeFirstResponder(self.field)
            })
        }
        if !h.isEmpty {
            m.addItem(.separator())
            m.addItem(ClosureItem(title: "Очистити історію", key: "") { UserDefaults.standard.removeObject(forKey: "search.history") })
        }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: histBtn.bounds.height + 2), in: histBtn)
    }

    private func apply(_ a: Answer) {
        saveBtn.isHidden = false
        sortBtn.isHidden = false
        plan = a.plan
        results = a.results
        let ms = String(format: "%.0f", max(a.results.millis, 1))
        let who = fromClaude ? "Claude зрозумів так. " : ""
        header.stringValue = who + (a.results.total == 0 ? "Нічого не знайдено (\(ms) мс)"
            : "Знайдено \(T.num(Int(a.results.total)))\(a.results.total > a.results.hits.count ? ", показано \(T.num(a.results.hits.count))" : "") за \(ms) мс")
        renderPlan()
        table.reloadData()
        if a.results.hits.isEmpty && !chatOn { start.show(history: [], nothing: true) } else { start.isHidden = true }
        if !a.results.hits.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false); table.scrollRowToVisible(0) }
    }

    private func renderPlan() {
        chipsRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let show = !plan.isSimple || fromClaude
        chipsRow.isHidden = !show
        if show {
            let lead = label(fromClaude ? "Claude:" : "Шукаю:", T.ui(11.5, .semibold), T.muted)
            lead.lineBreakMode = .byClipping
            lead.setContentCompressionResistancePriority(.required, for: .horizontal)
            chipsRow.addArrangedSubview(lead)
            for c in plan.chips where c.count == 2 {
                let isProject = c[0] == "Проєкт"
                let pill: NSView
                if isProject {
                    // «Проєкт: Альфатех ×» — a click takes the filter off.
                    let h = Hit()
                    h.baseColor = T.accent.withAlphaComponent(0.16)
                    h.hoverColor = T.accent.withAlphaComponent(0.3)
                    h.radius = 5
                    let name = c[1].components(separatedBy: " — ").first ?? c[1]
                    h.onClick = { [weak self] in self?.dropProject(name) }
                    h.toolTip = "Зняти фільтр проєкту «\(name)»"
                    h.setAccessibilityRole(.button)
                    h.setAccessibilityLabel("Зняти фільтр проєкту \(name)")
                    pill = h
                } else {
                    let f = Fill(T.hover)
                    f.wantsLayer = true
                    f.layer?.cornerRadius = 5
                    pill = f
                }
                let k = label(c[0], T.ui(11.5), isProject ? T.accent : T.muted)
                let v = label(c[1] + (isProject ? "  ×" : ""), T.ui(11.5, .medium), c[0] == "Дія" ? T.accent : T.fg)
                [k, v].forEach(pill.addSubview)
                NSLayoutConstraint.activate([
                    k.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8), k.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                    v.leadingAnchor.constraint(equalTo: k.trailingAnchor, constant: 5), v.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                    v.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8), pill.heightAnchor.constraint(equalToConstant: 24),
                ])
                chipsRow.addArrangedSubview(pill)
            }
        }
        let (online, offline) = split()
        switch plan.action {
        case "collect_copy", "collect_move":
            actionBar.isHidden = online.isEmpty && offline.isEmpty
            let verb = plan.action == "collect_copy" ? "скопіювати" : "перенести"
            let dest = destination?().lastPathComponent ?? "активну теку"
            var t = "Створити теку «\(plan.folder_name)» у «\(dest)» і \(verb) \(filesWord(UInt64(online.count)))"
            if !offline.isEmpty { t += " (ще \(offline.count) у шухляді — дочекаються диска)" }
            actionText.stringValue = t
        case "open":
            actionBar.isHidden = online.isEmpty
            actionText.stringValue = "Відкрити «\(online.first?.name ?? "")»"
        default:
            actionBar.isHidden = true
        }
        if thinking { actionBar.isHidden = true }
    }

    private func split() -> (online: [SearchHit], offline: [SearchHit]) {
        let fm = FileManager.default
        var on: [SearchHit] = [], off: [SearchHit] = []
        for h in results.hits where !h.is_dir || plan.kind == "folder" {
            if fm.fileExists(atPath: h.path) { on.append(h) } else if !h.diskHere { off.append(h) }
        }
        return (on, off)
    }

    // MARK: actions

    private func perform() {
        let (online, offline) = split()
        switch plan.action {
        case "collect_copy", "collect_move":
            guard !online.isEmpty || !offline.isEmpty else { return }
            hide()
            // Files on unplugged disks go too: they wait in «Чекають диск» and arrive when the disk is back (T9).
            collect?((online + offline).map { URL(fileURLWithPath: $0.path) }, plan.folder_name, plan.action == "collect_copy" ? .copy : .move)
        case "open":
            guard let h = online.first else { return }
            hide()
            NSWorkspace.shared.open(URL(fileURLWithPath: h.path))
        default:
            revealSelected()
        }
    }

    // MARK: conversation (T23)

    private func updateHint() {
        var keys: [(String, String)] = [("↵", "показати в панелі"), ("⌘↵", "відкрити")]
        if chatOn {
            keys = [("⇧↵", "спитати Claude"), ("⌘⇧↵", "подумай краще (Sonnet)")] + keys + [("Esc", "сховати, розмова лишиться")]
        } else {
            keys.append(("␣", "перегляд"))
            if Prefs.on(.claude) { keys.append(("⇧↵", "розмова з Claude")) }
            keys.append(("Esc", "закрити"))
        }
        let a = NSMutableAttributedString()
        for (k, what) in keys {
            a.append(NSAttributedString(string: k + "\u{00A0}", attributes: [.font: T.ui(11.5, .semibold), .foregroundColor: T.fg2]))
            a.append(NSAttributedString(string: what + "      ", attributes: [.font: T.ui(11.5), .foregroundColor: T.muted]))
        }
        hint.attributedStringValue = a
    }

    /// Widens the panel for the conversation column (or back) and redraws it.
    private func layoutChat() {
        let on = chatOn
        chat.isHidden = !on
        chatW.constant = on ? 340 : 0
        if let w = panel.constraints.first(where: { $0.firstAttribute == .width && $0.secondItem == nil }) {
            let room = (panel.superview?.bounds.width ?? 1200) - 40
            w.constant = on ? min(1120, max(780, room)) : 780
        }
        chat.render(conv)
        updateHint()
        field.placeholderString = on ? "Питай далі: «а тепер лише 4K», «де ще такі?»" : nil
    }

    /// What the window shows now, for Claude: «[Зараз у вікні: 66 файлів · Що: відео · Слова: дрон]».
    private func windowContext() -> String {
        guard !results.hits.isEmpty || !plan.chips.isEmpty else { return "" }
        let chips = plan.chips.filter { $0.count == 2 && $0[0] != "Де" }.map { "\($0[0]): \($0[1])" }
        return "[Зараз у вікні: \(results.total) файлів" + (chips.isEmpty ? "" : " · " + chips.joined(separator: " · ")) + "]\n"
    }

    private func askClaude(model: String = "haiku") {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        send(q, model: model)
    }

    /// A message from the user: an instant narrowing if the core understands it, otherwise Claude.
    func send(_ q: String, model: String) {
        guard !thinking else { NSSound.beep(); return }
        guard Prefs.on(.claude) else {
            header.stringValue = "Розмову з Claude вимкнено — увімкни в Налаштуваннях (⌘,) → Фішки"
            return
        }
        if chatOn, model == "haiku", let a = Core.refine(conv?.plan ?? plan, q) {
            preview = (q, a)
            acceptPreview(text: q)
            return
        }
        let context = chatOn ? windowContext() : ""
        if conv == nil {
            conv = Conversation(title: q)
            // The first question in the field becomes the conversation's start: what is shown so far stays.
        }
        conv?.messages.append(ChatMessage(role: "you", text: q))
        field.stringValue = ""
        preview = nil
        thinking = true
        layoutChat()
        chat.status.stringValue = model == "sonnet" ? "Claude (Sonnet) думає…" : "Claude думає…"
        header.stringValue = "Claude шукає по всіх дисках…"
        renderPlan()
        let started = conv?.id
        running = Agent.ask(context + q, session: conv?.session, model: model, progress: { [weak self] s in
            guard let self, self.conv?.id == started else { return }
            self.chat.status.stringValue = s
        }, done: { [weak self] turn in
            guard let self else { return }
            self.thinking = false
            self.running = nil
            self.chat.status.stringValue = ""
            guard self.conv?.id == started else { return }
            if let s = turn.session { self.conv?.session = s }
            if let e = turn.error {
                self.conv?.messages.append(ChatMessage(role: "error", text: e))
                self.header.stringValue = "Claude: \(e)"
                self.renderPlan()
            } else {
                let f = Core.agentFinal(turn.text)
                var args = f.show?.json ?? (f.structured ? nil : turn.lastArgs)
                if f.show == nil && f.structured && !f.action.isEmpty { args = turn.lastArgs }
                if var a = args, !f.action.isEmpty, var o = (try? JSONSerialization.jsonObject(with: Data(a.utf8))) as? [String: Any] {
                    o["action"] = f.action
                    o["folder_name"] = f.folder_name
                    if let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) { a = s; args = a }
                }
                let secs = String(format: "%.1f", turn.seconds).replacingOccurrences(of: ".", with: ",")
                self.conv?.messages.append(ChatMessage(role: "claude", text: f.reply.isEmpty ? "Готово." : f.reply, suggestions: f.suggestions,
                                                       meta: "\(model == "sonnet" ? "Sonnet" : "Haiku") · \(secs) с"))
                if let args, let a = Core.agentRun(args) {
                    self.conv?.showArgs = args
                    self.conv?.plan = a.plan
                    self.fromClaude = true
                    self.apply(a)
                } else {
                    self.header.stringValue = "Claude відповів — список праворуч той самий"
                    self.renderPlan()
                }
            }
            self.conv?.updated = Date()
            if let c = self.conv { ChatStore.save(c) }
            self.layoutChat()
        })
        if running == nil && thinking { // failed to start: `done` already ran
            thinking = false
        }
    }

    /// Typing inside a conversation: the list stays; a narrowing the core understands shows at once.
    private func typedInChat(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !thinking else {
            preview = nil
            if let c = conv, let args = c.showArgs, c.plan != nil, !thinking {
                restoreList(c, args: args)
            }
            return
        }
        let base = conv?.plan ?? plan
        queue.async { [weak self] in
            let a = Core.refine(base, t)
            DispatchQueue.main.async {
                guard let self, self.chatOn, self.field.stringValue == q else { return }
                if let a {
                    self.preview = (q, a)
                    self.fromClaude = false
                    self.apply(a)
                    self.header.stringValue = "Уточнив миттєво: \(a.results.total) — ↵ прийняти, ⇧↵ спитати Claude"
                } else {
                    self.preview = nil
                    self.header.stringValue = "⇧↵ — спитати Claude: «\(t)»"
                }
            }
        }
    }

    private func restoreList(_ c: Conversation, args: String) {
        let p = c.plan
        queue.async { [weak self] in
            let a = p.flatMap { try? Core.runPlan($0, limit: 1000) } ?? Core.agentRun(args)
            DispatchQueue.main.async {
                guard let self, let a, self.conv?.id == c.id else { return }
                self.fromClaude = true
                self.apply(a)
            }
        }
    }

    /// ↵ on an instant narrowing: it joins the conversation, no Claude needed.
    private func acceptPreview(text: String? = nil) {
        guard let pv = preview else { return }
        let q = text ?? pv.text
        conv?.messages.append(ChatMessage(role: "you", text: q))
        conv?.messages.append(ChatMessage(role: "rl", text: "Звузив список: \(pv.answer.results.total) " + (pv.answer.results.total == 1 ? "файл" : "файлів") + "."))
        conv?.plan = pv.answer.plan
        if let d = try? JSONEncoder().encode(pv.answer.plan) { conv?.showArgs = String(data: d, encoding: .utf8) }
        conv?.updated = Date()
        if let c = conv { ChatStore.save(c) }
        preview = nil
        field.stringValue = ""
        fromClaude = true
        apply(pv.answer)
        header.stringValue = "Звузив миттєво: \(pv.answer.results.total)"
        layoutChat()
    }

    /// «＋ Нова»: the conversation goes to history, the panel is plain search again.
    func endConversation() {
        running?.terminate()
        running = nil
        thinking = false
        if let c = conv { ChatStore.save(c) }
        conv = nil
        preview = nil
        field.stringValue = ""
        fromClaude = false
        layoutChat()
        showEmpty()
        focus()
    }

    /// Opens a conversation from history and carries on from it.
    func open(_ c: Conversation) {
        guard !thinking else { NSSound.beep(); return }
        conv = c
        preview = nil
        field.stringValue = ""
        layoutChat()
        if let args = c.showArgs { restoreList(c, args: args) }
        focus()
    }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        let mods = NSEvent.modifierFlags
        if !suggest.isHidden {
            switch sel {
            case #selector(NSResponder.moveDown(_:)): suggest.move(1); return true
            case #selector(NSResponder.moveUp(_:)): suggest.move(-1); return true
            case #selector(NSResponder.insertTab(_:)): suggest.pick(); return true
            case #selector(NSResponder.insertNewline(_:)) where mods.intersection([.shift, .command, .option]).isEmpty:
                suggest.pick(); return true
            case #selector(NSResponder.cancelOperation(_:)): suggest.hide(); return true // Esc: only the list goes
            default: break
            }
        }
        switch sel {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if mods.contains(.shift) && mods.contains(.command) { askClaude(model: "sonnet") }
            else if mods.contains(.shift) { askClaude() }
            else if chatOn, let pv = preview, pv.text == field.stringValue { acceptPreview() }
            else if mods.contains(.command) { openSelected() }
            else if mods.contains(.option) { revealSelected() }
            else if ["collect_copy", "collect_move", "open"].contains(plan.action) { perform() }
            else { revealSelected() }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if field.stringValue.isEmpty { hide() }
            else if chatOn { field.stringValue = ""; typedInChat("") }
            else { field.stringValue = ""; fromClaude = false; showEmpty() }
            return true
        default: return false
        }
    }

    // MARK: projects (T8)

    /// The word being typed, if it starts with #.
    private var typedHash: String? {
        let s = field.stringValue
        guard !s.isEmpty, !s.hasSuffix(" "), let last = s.split(separator: " ").last, last.hasPrefix("#") else { return nil }
        return String(last)
    }

    private func updateSuggest() {
        guard let t = typedHash else { suggest.hide(); return }
        let hints = Core.projectsSuggest(t)
        suggest.show(hints, typed: t)
    }

    /// `#вол` → `#Альфатех ` (spaces in a name become _, the core ignores them).
    private func complete(_ name: String) {
        var parts = field.stringValue.components(separatedBy: " ")
        if let last = parts.last, last.hasPrefix("#") { parts.removeLast() }
        parts.append("#\(name.replacingOccurrences(of: " ", with: "_"))")
        let text = parts.joined(separator: " ") + " "
        field.stringValue = text
        field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        suggest.hide()
        excluded.remove(name)
        fromClaude = false
        run(text)
    }

    /// Takes a project filter off: the `#…` that named it leaves the field; a name said in words is set aside.
    func dropProject(_ name: String) {
        if fromClaude {
            plan.projects.removeAll { $0 == name }
            plan.chips = []
            if let a = try? Core.runPlan(plan, limit: 1000) { apply(a) }
            return
        }
        let words = field.stringValue.components(separatedBy: " ")
        let kept = words.filter { w in
            guard w.hasPrefix("#"), w.count > 1 else { return true }
            let best = Core.projectsSuggest(w, limit: 1).first?.name ?? String(w.dropFirst())
            return best != name
        }
        if kept.count != words.count {
            field.stringValue = kept.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        } else {
            excluded.insert(name)
        }
        let q = field.stringValue
        if q.trimmingCharacters(in: .whitespaces).isEmpty { showEmpty() } else { run(q) }
    }

    private func move(_ d: Int) {
        guard !results.hits.isEmpty else { return }
        let r = min(max(table.selectedRow + d, 0), results.hits.count - 1)
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
        browsing = true
        reloadQuickLook()
    }

    private var selected: SearchHit? { results.hits.indices.contains(table.selectedRow) ? results.hits[table.selectedRow] : nil }

    @objc func revealSelected() {
        guard let h = selected else { return }
        guard FileManager.default.fileExists(atPath: h.path) else {
            notify?(h.diskHere ? "«\(h.name)» уже не тут: його перенесли або видалили." : "«\(h.name)» лежить на диску \(h.volume), а він у шухляді. Підключи його, і файл відкриється.")
            return
        }
        remember(field.stringValue)
        hide()
        reveal?(URL(fileURLWithPath: h.path))
    }

    private func openSelected() {
        guard let h = selected else { return }
        guard FileManager.default.fileExists(atPath: h.path) else { revealSelected(); return }
        remember(field.stringValue)
        hide()
        NSWorkspace.shared.open(URL(fileURLWithPath: h.path))
    }

    // MARK: right click (results are files too: the same actions as in the panes)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard results.hits.indices.contains(row) else { return }
        if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let hits = table.selectedRowIndexes.compactMap { results.hits.indices.contains($0) ? results.hits[$0] : nil }
        let here = hits.filter { FileManager.default.fileExists(atPath: $0.path) }
        let urls = here.map { URL(fileURLWithPath: $0.path) }
        let app = NSApp.delegate as? AppDelegate
        if hits.count == 1, let h = here.first {
            menu.addItem(ClosureItem(title: "Відкрити", key: "") { [weak self] in self?.hide(); NSWorkspace.shared.open(URL(fileURLWithPath: h.path)) })
            menu.addItem(ClosureItem(title: "Показати в панелі", key: "") { [weak self] in self?.revealSelected() })
        } else if hits.count == 1 {
            menu.addItem(ClosureItem(title: hits[0].diskHere ? "Файл уже не тут: його перенесли або видалили" : "Диск «\(hits[0].volume)» у шухляді — файл відкриється після підключення", key: "") {})
            menu.items.last?.isEnabled = false
        }
        menu.addItem(ClosureItem(title: hits.count == 1 ? "Копіювати шлях" : "Копіювати шляхи", key: "") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hits.map(\.path).joined(separator: "\n"), forType: .string)
        })
        menu.addItem(keyedItem("Покласти на полицю", "⌘B") { [weak self] in
            guard let self, let app else { return }
            app.shelf.add(self.shelfAdds())
        })
        guard !urls.isEmpty else { return }
        menu.addItem(ClosureItem(title: "Інформація", key: "") { [weak self] in
            InfoController.show(here.map { URL(fileURLWithPath: $0.path, isDirectory: $0.is_dir) }, over: self?.panel.window)
        })
        menu.addItem(.separator())
        if let conv = Convert.menuItem(for: urls, window: { [weak self] in self?.panel.window }, start: { u, o in app?.convert(u, o) }) { menu.addItem(conv) }
        if urls.allSatisfy({ Core.isArchive($0.path) && !$0.hasDirectoryPath }) {
            menu.addItem(ClosureItem(title: urls.count == 1 ? "Розпакувати сюди" : "Розпакувати сюди (\(urls.count))", key: "") {
                for a in urls { Archive.extract(ArcExtract(archive: a.path)) }
            })
        }
        menu.addItem(ClosureItem(title: "Стиснути в zip", key: "") { [weak self] in Archive.compress(urls, format: "zip", window: self?.panel.window) })
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { results.hits.count }

    /// Dragged results: real files when the disk is here, and always a hit with its disk, so the shelf (T13) takes
    /// files from unplugged disks too.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let h = results.hits[row]
        let item = NSPasteboardItem()
        if FileManager.default.fileExists(atPath: h.path) { item.setString(URL(fileURLWithPath: h.path).absoluteString, forType: .fileURL) }
        if let d = try? JSONEncoder().encode(Self.shelfAdd(h)) { item.setString(String(decoding: d, as: UTF8.self), forType: .rustliftHit) }
        return item
    }

    static func shelfAdd(_ h: SearchHit) -> ShelfAdd { ShelfAdd(path: h.path, uuid: h.uuid, volume: h.volume, size: h.size, is_dir: h.is_dir) }

    /// ⌘B in the search: the chosen results, unplugged ones included.
    func shelfAdds() -> [ShelfAdd] {
        table.selectedRowIndexes.compactMap { results.hits.indices.contains($0) ? Self.shelfAdd(results.hits[$0]) : nil }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HitRow() }

    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let h = results.hits[row]
        let v = (tableView.makeView(withIdentifier: .init("hit"), owner: self) as? HitCell) ?? HitCell()
        v.identifier = .init("hit")
        let typed = field.stringValue.split(separator: " ").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".«»\"#@><")) }
        v.set(h, words: typed)
        return v
    }
}

final class HitRow: NSTableRowView {
    override func drawSelection(in r: NSRect) {
        T.sel.setFill(); NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
    override var isEmphasized: Bool { get { true } set {} }
}

extension SearchHit {
    /// The disk is plugged in. A file missing on such a disk was moved or deleted, it is not «in the drawer».
    var diskHere: Bool {
        let parts = path.split(separator: "/", maxSplits: 2)
        guard parts.count >= 2, parts[0] == "Volumes" else { return true }
        return FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])")
    }
}

final class HitCell: NSView {
    private let icon = NSImageView()
    private let name = label("", T.ui(13, .medium), T.fg)
    private let path = label("", T.ui(11.5), T.muted)
    private let disk = label("", T.ui(11.5), T.fg2)
    private let drawer = label(" у шухляді ", T.ui(10.5, .medium), T.onAccent)
    private let meta = label("", T.digits(11.5), T.muted)
    private let date = label("", T.digits(11.5), T.muted)

    init() {
        super.init(frame: .zero)
        icon.translatesAutoresizingMaskIntoConstraints = false
        drawer.wantsLayer = true
        drawer.drawsBackground = true
        drawer.backgroundColor = T.accent.withAlphaComponent(0.14)   // quiet: on a drawer disk every row has it
        drawer.textColor = T.accent
        drawer.layer?.cornerRadius = 3
        meta.alignment = .right
        [icon, name, path, disk, drawer, meta, date].forEach(addSubview)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 26), icon.heightAnchor.constraint(equalToConstant: 26),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), name.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            name.trailingAnchor.constraint(lessThanOrEqualTo: disk.leadingAnchor, constant: -12),
            path.leadingAnchor.constraint(equalTo: name.leadingAnchor), path.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            path.trailingAnchor.constraint(lessThanOrEqualTo: disk.leadingAnchor, constant: -12),
            date.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), date.centerYAnchor.constraint(equalTo: centerYAnchor),
            date.widthAnchor.constraint(equalToConstant: 108),
            meta.trailingAnchor.constraint(equalTo: date.leadingAnchor, constant: -14), meta.centerYAnchor.constraint(equalTo: centerYAnchor),
            meta.widthAnchor.constraint(equalToConstant: 72),
            drawer.trailingAnchor.constraint(equalTo: meta.leadingAnchor, constant: -10), drawer.centerYAnchor.constraint(equalTo: centerYAnchor),
            disk.trailingAnchor.constraint(equalTo: drawer.leadingAnchor, constant: -6), disk.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        name.lineBreakMode = .byTruncatingMiddle
        path.lineBreakMode = .byTruncatingHead
        disk.setContentCompressionResistancePriority(.required, for: .horizontal)
        drawer.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ h: SearchHit, words: [String]) {
        let online = FileManager.default.fileExists(atPath: h.path)
        name.attributedStringValue = highlighted(h.name, words: words, font: T.ui(13, .medium), color: online ? T.fg : T.fg2)
        path.stringValue = (h.path as NSString).deletingLastPathComponent
        disk.stringValue = h.volume
        drawer.isHidden = online
        drawer.stringValue = h.diskHere ? " уже не тут " : " у шухляді "
        drawer.toolTip = h.diskHere ? "Диск підключений, але файл звідси перенесли або видалили. Каталог оновиться з наступним обходом диска." : "Диск не підключено"
        if online {
            icon.image = NSWorkspace.shared.icon(forFile: h.path)
        } else if h.is_dir {
            icon.image = NSWorkspace.shared.icon(for: .folder)
        } else {
            let ext = (h.name as NSString).pathExtension
            icon.image = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        icon.alphaValue = online ? 1 : 0.55
        meta.stringValue = h.is_dir ? "—" : T.size(h.size)
        date.attributedStringValue = T.whenColumn(Int64(h.mtime), font: T.digits(11.5))
        date.textColor = T.muted
    }
}

/// Global hotkey that brings Rustlift forward with the search field focused: ⌘Space when the Spotlight shortcut is
/// switched off in System Settings, otherwise ⌥Space (⌘Space stays Spotlight's).
final class HotKey {
    private var ref: EventHotKeyRef?
    private static var action: (() -> Void)?

    /// Spotlight's «Show Spotlight search» is symbolic hotkey 64; missing from the plist = on (the macOS default).
    static var spotlightHasCmdSpace: Bool {
        guard let all = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys"),
              let s = all["64"] as? [String: Any] else { return true }
        return (s["enabled"] as? Bool) ?? ((s["enabled"] as? Int).map { $0 != 0 } ?? true)
    }
    static var modifiers: UInt32 { spotlightHasCmdSpace ? UInt32(optionKey) : UInt32(cmdKey) }
    static var label: String { spotlightHasCmdSpace ? "⌥Space" : "⌘Space" }

    init(keyCode: UInt32 = UInt32(kVK_Space), modifiers: UInt32 = HotKey.modifiers, action: @escaping () -> Void) {
        HotKey.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.action?() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x524C4654), id: 1) // "RLFT"
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }

    deinit { if let ref { UnregisterEventHotKey(ref) } }
}

/// The drop-down under the search field while a `#…` is typed: projects, best first, with where they lie.
final class ProjectSuggest: Fill {
    var onPick: ((String) -> Void)?
    private let stack = NSStackView()
    private var hints: [ProjectHint] = []
    private var sel = 0

    init() {
        super.init(T.field)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = T.border.cgColor
        shadow = { let s = NSShadow(); s.shadowBlurRadius = 18; s.shadowColor = NSColor(white: 0, alpha: 0.6); s.shadowOffset = NSSize(width: 0, height: -6); return s }()
        isHidden = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
        setAccessibilityRole(.list)
        setAccessibilityLabel("Проєкти")
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ list: [ProjectHint], typed: String) {
        hints = list
        sel = 0
        rebuild(typed: typed)
        isHidden = false
    }

    func hide() { isHidden = true; hints = [] }

    func move(_ d: Int) {
        guard !hints.isEmpty else { return }
        sel = (sel + d + hints.count) % hints.count
        rebuild(typed: nil)
    }

    func pick() {
        guard hints.indices.contains(sel) else { hide(); return }
        onPick?(hints[sel].name)
    }

    private var lastTyped = ""

    private func rebuild(typed: String?) {
        if let typed { lastTyped = typed }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let head = label(hints.isEmpty ? "Нема проєкту «\(lastTyped.dropFirst())»" : "Проєкт  ↑↓ вибрати   ↵ або Tab підставити   Esc сховати",
                         T.ui(11.5), T.muted)
        stack.addArrangedSubview(head)
        for (i, h) in hints.enumerated() {
            let row = Hit()
            row.radius = 5
            row.baseColor = i == sel ? T.sel : .clear
            row.hoverColor = i == sel ? T.sel : T.hover
            row.onClick = { [weak self] in self?.onPick?(h.name) }
            row.setAccessibilityRole(.button)
            row.setAccessibilityLabel("Проєкт \(h.name)")
            let n = label("#" + h.name, T.ui(13, .medium), i == sel ? T.accent : T.fg)
            let wh = label(place(h), T.ui(11.5), T.muted)
            wh.lineBreakMode = .byTruncatingMiddle
            [n, wh].forEach(row.addSubview)
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 28), row.widthAnchor.constraint(equalToConstant: 446),
                n.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8), n.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                wh.leadingAnchor.constraint(equalTo: n.trailingAnchor, constant: 10), wh.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                wh.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -8),
            ])
            n.setContentCompressionResistancePriority(.required, for: .horizontal)
            stack.addArrangedSubview(row)
        }
    }

    /// «Mac + KINGSTON», or «лише тексти на Маці».
    private func place(_ h: ProjectHint) -> String {
        var disks: [String] = []
        for f in h.folders {
            let d = f.hasPrefix("/Volumes/") ? String(f.dropFirst(9).split(separator: "/").first ?? "") : "Мак"
            if !disks.contains(d) { disks.append(d) }
        }
        return disks.isEmpty ? "без тек" : disks.joined(separator: " + ")
    }
}

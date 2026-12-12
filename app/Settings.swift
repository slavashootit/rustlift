// «Налаштування» (⌘,, T15): Бічне меню · Кнопки · Фішки · Вигляд. Everything applies at once and goes into
// settings.json; each tab has «Повернути як було» for itself only.
import AppKit

final class SettingsWindow: NSWindowController {
    weak var app: AppDelegate?
    private(set) var tab = 0
    static let tabs = [("sidebar", "Бічне меню", "sidebar.left"), ("toolbar", "Кнопки", "rectangle.topthird.inset.filled"),
                       ("features", "Фішки", "switch.2"), ("look", "Вигляд", "paintpalette"),
                       ("mouse", "Мишка", "computermouse"), ("accounts", "Акаунти", "person.crop.circle"),
                       ("extras", "Додатково", "shippingbox")]
    private var observer: Any?

    convenience init(app: AppDelegate?) {
        let w = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 700),
                         styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "Налаштування"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        self.init(window: w)
        self.app = app
        rebuild()
        w.center()
        // Changes made elsewhere (the sidebar, the toolbar palette) show here too.
        observer = NotificationCenter.default.addObserver(forName: Prefs.changed, object: nil, queue: .main) { [weak self] n in
            guard let self, (n.object as? String) != "look", self.window?.isVisible == true, !self.editing else { return }
            self.rebuild()
        }
    }

    /// True while this window itself is changing a setting (no rebuild under the user's hands).
    private var editing = false
    private func change(_ section: String, _ f: (inout AppSettings) -> Void) {
        editing = true
        Prefs.update(section, f)
        editing = false
    }

    func show(tab t: Int? = nil) {
        if let t { tab = t; rebuild() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Draws the window again (after a look change, or another tab).
    func rebuild() {
        guard let w = window else { return }
        w.appearance = NSApp.appearance
        let root = Fill(T.bg)
        w.contentView = root
        let top = Fill(T.chrome)
        let line = Fill(T.line)
        let title = label("Налаштування", T.ui(15, .semibold), T.fg)
        let tabs = NSStackView()
        tabs.spacing = 4
        tabs.translatesAutoresizingMaskIntoConstraints = false
        for (i, t) in Self.tabs.enumerated() {
            let h = Hit()
            h.baseColor = i == tab ? T.selSide : .clear
            h.hoverColor = T.hover
            h.radius = 6
            h.onClick = { [weak self] in self?.tab = i; self?.rebuild() }
            h.setAccessibilityLabel(t.1); h.setAccessibilityRole(.radioButton)
            h.setAccessibilityValue(i == tab ? "вибрано" : "")
            let ic = symbol(t.2, 12, i == tab ? T.accent : T.muted)
            let l = label(t.1, T.ui(12.5, i == tab ? .semibold : .regular), i == tab ? T.fg : T.fg2)
            [ic, l].forEach(h.addSubview)
            NSLayoutConstraint.activate([
                h.heightAnchor.constraint(equalToConstant: 30),
                ic.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 10), ic.centerYAnchor.constraint(equalTo: h.centerYAnchor),
                l.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 7), l.centerYAnchor.constraint(equalTo: h.centerYAnchor),
                l.trailingAnchor.constraint(equalTo: h.trailingAnchor, constant: -12),
            ])
            tabs.addArrangedSubview(h)
        }
        let body = content(Self.tabs[tab].0)
        body.translatesAutoresizingMaskIntoConstraints = false
        let foot = Fill(T.chrome)
        let footLine = Fill(T.line)
        let reset = NSButton(title: "Повернути як було", target: self, action: #selector(resetTab))
        reset.bezelStyle = .rounded
        reset.translatesAutoresizingMaskIntoConstraints = false
        reset.toolTip = "Лише вкладка «\(Self.tabs[tab].1)»; решта лишається як є"
        let saved = label("Зберігається одразу — ~/Library/Application Support/Rustlift/settings.json", T.ui(11.5), T.muted)
        [top, line, title, tabs, body, foot, footLine, reset, saved].forEach(root.addSubview)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor), top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor), top.heightAnchor.constraint(equalToConstant: 96),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 84), title.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), tabs.bottomAnchor.constraint(equalTo: top.bottomAnchor, constant: -10),
            line.topAnchor.constraint(equalTo: top.bottomAnchor), line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            body.topAnchor.constraint(equalTo: line.bottomAnchor), body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor), body.bottomAnchor.constraint(equalTo: footLine.topAnchor),
            footLine.leadingAnchor.constraint(equalTo: root.leadingAnchor), footLine.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footLine.heightAnchor.constraint(equalToConstant: 1), footLine.bottomAnchor.constraint(equalTo: foot.topAnchor),
            foot.leadingAnchor.constraint(equalTo: root.leadingAnchor), foot.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            foot.bottomAnchor.constraint(equalTo: root.bottomAnchor), foot.heightAnchor.constraint(equalToConstant: 52),
            reset.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), reset.centerYAnchor.constraint(equalTo: foot.centerYAnchor),
            saved.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), saved.centerYAnchor.constraint(equalTo: foot.centerYAnchor),
            saved.trailingAnchor.constraint(lessThanOrEqualTo: reset.leadingAnchor, constant: -12),
        ])
    }

    @objc private func resetTab() {
        let section = Self.tabs[tab].0
        if section == "toolbar" { Prefs.reset("context") }
        Prefs.reset(section)
        rebuild()
    }

    // MARK: tabs

    private func content(_ section: String) -> NSView {
        switch section {
        case "sidebar": return sidebarTab()
        case "toolbar": return buttonsTab()
        case "features": return featuresTab()
        case "mouse": return mouseTab()
        case "accounts": return accountsTab()
        case "extras": return extrasTab()
        default: return lookTab()
        }
    }

    func page(_ rows: [NSView]) -> NSView {
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 24, bottom: 18, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        for r in rows { r.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -48).isActive = true }
        return scroll
    }

    private func heading(_ t: String) -> NSTextField { label(t, T.ui(13, .semibold), T.fg) }
    private func note(_ t: String, width: CGFloat = 680) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: t)
        l.font = T.ui(11.5); l.textColor = T.muted
        l.translatesAutoresizingMaskIntoConstraints = false
        l.preferredMaxLayoutWidth = width
        return l
    }

    private func sidebarTab() -> NSView {
        let rows = Prefs.s.sidebar.map { s -> ReorderList.Row in
            let f = Sidebar.feature(of: s.id)
            return ReorderList.Row(id: s.id, title: Sidebar.sectionNames[s.id] ?? s.id, on: s.shown,
                                   note: Prefs.on(f) ? "" : "«\(f?.title ?? "")» вимкнено у Фішках — розділу не видно")
        }
        let list = ReorderList(rows: rows)
        list.onToggle = { [weak self] id, on in self?.change("sidebar") { s in if let i = s.sidebar.firstIndex(where: { $0.id == id }) { s.sidebar[i].shown = on } } }
        list.onMove = { [weak self] from, to in self?.change("sidebar") { s in s.sidebar.moveItem(from: from, to: to) } }
        return page([
            heading("Розділи бічного меню"),
            note("Прапорець — показувати. Перетягни рядок, щоб змінити порядок (або перетягни заголовок розділу прямо в боковому меню)."),
            list,
            heading("Теки в розділах"),
            note("Улюблені, Проєкти й Розумні теки: перетягуй рядки в боковому меню, щоб змінити порядок; кинь теку з панелі чи Finder на «Улюблені» або «Проєкти», щоб додати. Правий клік → «Прибрати з меню» — прибирає лише рядок у меню, тека на диску лишається."),
        ])
    }

    private func buttonsTab() -> NSView {
        let customize = NSButton(title: "Налаштувати панель…", target: self, action: #selector(customizeToolbar))
        customize.bezelStyle = .rounded
        let names: [String] = Prefs.s.toolbar.compactMap { id in
            guard Prefs.on(Actions.toolbarFeature(id)) else { return nil }
            if let n = Actions.toolbarNames[id] { return n }
            return Actions.toolbarAct[id].flatMap { a in Actions.all(nil).first { $0.id == a }?.title.replacingOccurrences(of: "…", with: "") }
        }
        let now = note("Зараз: " + (names.isEmpty ? "порожньо" : names.joined(separator: " · ")))
        let rows = Prefs.s.context.compactMap { c -> ReorderList.Row? in
            guard let item = Actions.context.first(where: { $0.id == c.id }) else { return nil }
            return ReorderList.Row(id: c.id, title: item.title, on: c.shown, note: Prefs.on(item.feature) ? "" : "«\(item.feature?.title ?? "")» вимкнено у Фішках")
        }
        let list = ReorderList(rows: rows)
        list.onToggle = { [weak self] id, on in self?.change("context") { s in if let i = s.context.firstIndex(where: { $0.id == id }) { s.context[i].shown = on } } }
        list.onMove = { [weak self] from, to in self?.change("context") { s in s.context.moveItem(from: from, to: to) } }
        return page([
            heading("Панель інструментів"),
            note("Перетягуй кнопки на панель і з неї, міняй порядок; там же — типовий набір. Кнопки вимкнених фішок ховаються, але повернуться, щойно фішку ввімкнеш."),
            customize, now,
            heading("Правий клік на файлі"),
            note("Прапорець — показувати пункт. Перетягни, щоб змінити порядок."),
            list,
        ])
    }

    @objc private func customizeToolbar() {
        guard let app, let tb = app.window.toolbar else { return }
        app.window.makeKeyAndOrderFront(nil)
        tb.runCustomizationPalette(nil)
    }

    private func featuresTab() -> NSView {
        var rows: [NSView] = [note("Вимкнена фішка зникає з меню, кнопок, бічного меню, правого кліку й палітри ⌘K і не працює у фоні. Дані (каталоги, черга, полиця) лишаються на місці.")]
        for f in Feature.allCases {
            let sw = NSSwitch()
            sw.state = Prefs.on(f) ? .on : .off
            sw.controlSize = .small
            sw.setAccessibilityLabel(f.title)
            sw.translatesAutoresizingMaskIntoConstraints = false
            let t = label(f.title, T.ui(13, .medium), T.fg)
            let n = note(f.note, width: 520)
            let h = NSView(); h.translatesAutoresizingMaskIntoConstraints = false
            [sw, t, n].forEach(h.addSubview)
            NSLayoutConstraint.activate([
                sw.leadingAnchor.constraint(equalTo: h.leadingAnchor), sw.topAnchor.constraint(equalTo: h.topAnchor, constant: 2),
                t.leadingAnchor.constraint(equalTo: sw.trailingAnchor, constant: 12), t.topAnchor.constraint(equalTo: h.topAnchor, constant: 2),
                n.leadingAnchor.constraint(equalTo: t.leadingAnchor), n.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 2),
                n.trailingAnchor.constraint(equalTo: h.trailingAnchor), n.bottomAnchor.constraint(equalTo: h.bottomAnchor, constant: -4),
                h.widthAnchor.constraint(equalToConstant: 700),
            ])
            let target = SwitchTarget { [weak self] on in self?.change("features") { $0.features[f.rawValue] = on } }
            sw.target = target; sw.action = #selector(SwitchTarget.fire(_:))
            objc_setAssociatedObject(sw, "t", target, .OBJC_ASSOCIATION_RETAIN)
            rows.append(h)
        }
        return page(rows)
    }

    private func lookTab() -> NSView {
        let look = Prefs.s.look
        // Accent swatches.
        let swatches = NSStackView()
        swatches.spacing = 10
        let accents = T.palette?.accents ?? []
        for a in accents {
            let on = a.id == look.accent
            let h = Swatch(color: NSColor(hex: T.hex(T.isLight ? a.light : a.dark)), on: on)
            h.toolTip = a.name
            h.setAccessibilityLabel("Акцент \(a.name)\(on ? ", вибрано" : "")")
            h.onClick = { Prefs.update("look") { $0.look.accent = a.id } }
            swatches.addArrangedSubview(h)
        }
        let accentName = note((accents.first { $0.id == look.accent }?.name ?? "") + " — кнопки, позначки, виділення. Усі варіанти перевірені на контраст (≥ 4,5 : 1) у темній і світлій темі.")
        // Each card is written in its own typeface, so the choice is seen before it is made.
        let fonts = NSStackView()
        fonts.spacing = 8
        for f in T.families {
            let on = f.id == look.family
            let card = Hit()
            card.baseColor = on ? T.sel : T.field
            card.hoverColor = on ? T.sel : T.hover
            card.radius = 8
            card.onClick = { Prefs.update("look") { $0.look.family = f.id } }
            card.accessibleName = "Шрифт \(f.name)\(on ? ", вибрано" : "")"
            let sample = label("Ґава 17", T.face(f.id, 17, .medium), on ? T.selFg : T.fg)
            let name = label(f.name, T.face(f.id, 11.5, .regular), on ? T.accent : T.muted)
            [sample, name].forEach(card.addSubview)
            fonts.addArrangedSubview(card)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalToConstant: 104), card.heightAnchor.constraint(equalToConstant: 54),
                sample.centerXAnchor.constraint(equalTo: card.centerXAnchor), sample.topAnchor.constraint(equalTo: card.topAnchor, constant: 7),
                name.centerXAnchor.constraint(equalTo: card.centerXAnchor), name.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),
            ])
        }
        func seg(_ items: [(String, String)], _ current: String, _ set: @escaping (String) -> Void) -> NSSegmentedControl {
            let s = NSSegmentedControl(labels: items.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
            calmSegments(s)
            s.selectedSegment = items.firstIndex { $0.0 == current } ?? 0
            let t = SwitchTarget { _ in set(items[max(s.selectedSegment, 0)].0) }
            s.target = t; s.action = #selector(SwitchTarget.fire(_:))
            objc_setAssociatedObject(s, "t", t, .OBJC_ASSOCIATION_RETAIN)
            return s
        }
        let theme = seg([("system", "Як у системі"), ("dark", "Темна"), ("light", "Світла")], look.theme) { v in Prefs.update("look") { $0.look.theme = v } }
        let density = seg([("compact", "Щільно"), ("normal", "Звично"), ("roomy", "Просторо")], look.density) { v in Prefs.update("look") { $0.look.density = v } }
        let panes = seg([("1", "Одна"), ("2", "Дві")], String(look.panes)) { v in Prefs.update("look") { $0.look.panes = Int(v) ?? 2 } }
        let motion = seg([("system", "Як у системі"), ("reduce", "Завжди"), ("full", "Ні")], look.motion) { v in Prefs.update("look") { $0.look.motion = v } }
        let shelfAt = seg([("right", "Праворуч"), ("top", "Смугою зверху")], Prefs.s.ui.shelf) { v in Prefs.update("shelf") { $0.ui.shelf = v } }
        let viewer = NSSwitch()
        viewer.state = DefaultViewer.isOn ? .on : .off
        viewer.setAccessibilityLabel("Відкривати теки в Rustlift замість Finder")
        let vt = SwitchTarget { [weak self] on in
            let t = DefaultViewer.set(on)
            self?.app?.note(t)
        }
        viewer.target = vt; viewer.action = #selector(SwitchTarget.fire(_:))
        objc_setAssociatedObject(viewer, "t", vt, .OBJC_ASSOCIATION_RETAIN)
        let barSwitch = NSSwitch()
        barSwitch.state = look.size_bar ? .on : .off
        barSwitch.setAccessibilityLabel("Смужка частки розміру у списку")
        let bt = SwitchTarget { on in Prefs.update("look") { $0.look.size_bar = on } }
        barSwitch.target = bt; barSwitch.action = #selector(SwitchTarget.fire(_:))
        objc_setAssociatedObject(barSwitch, "t", bt, .OBJC_ASSOCIATION_RETAIN)
        let fontL = label("\(look.font) pt", T.digits(11.5), T.fg2)
        let step = NSStepper()
        step.minValue = 11; step.maxValue = 16; step.integerValue = look.font
        step.setAccessibilityLabel("Розмір шрифту")
        let st = SwitchTarget { _ in Prefs.update("look") { $0.look.font = step.integerValue } }
        step.target = st; step.action = #selector(SwitchTarget.fire(_:))
        objc_setAssociatedObject(step, "t", st, .OBJC_ASSOCIATION_RETAIN)
        let fontRow = NSStackView(views: [step, fontL])
        func row(_ t: String, _ v: NSView, _ hint: String = "") -> NSView {
            let l = label(t, T.ui(13), T.fg)
            let stack = NSStackView(views: [l, v] + (hint.isEmpty ? [] : [note(hint, width: 300)]))
            stack.spacing = 14; stack.alignment = .firstBaseline
            l.widthAnchor.constraint(equalToConstant: 170).isActive = true
            return stack
        }
        return page([
            heading("Акцент"), swatches, accentName,
            heading("Шрифт"), fonts,
            row("Тема", theme, "Світла — «Монтажна» на теплому папері"),
            row("Щільність рядків", density),
            row("Розмір шрифту", fontRow, "13 — як було"),
            row("Панелей при запуску", panes, "⌥⌘2 перемикає наживо"),
            row("Зменшити рух", motion, "Вимикає всі пружини: ковзне виділення, вкладки, вхід у теку, пошук, пілюлю статусу, касету «в шухляду»"),
            row("Смужка розміру", barSwitch, "Тонка смужка під розміром файлу: яку частку він займає від найбільшого в теці"),
            row("Кошик збирання", shelfAt, "Або потягни заголовок полиці вгору чи вправо"),
            row("Замість Finder", viewer, "«Показати у Finder» з інших програм (Telegram, Chrome…) відкриває Rustlift. Теки з Dock і робочий стіл macOS лишає Finder-ові"),
        ])
    }
}

extension SettingsWindow {
    /// «Мишка» (T18): side buttons, middle button, thumb wheel, and how to keep Logi Options+ from eating them.
    func mouseTab() -> NSView {
        let m = Prefs.s.ui.mouse
        func seg(_ items: [(String, String)], _ current: String, _ set: @escaping (String) -> Void) -> NSSegmentedControl {
            let s = NSSegmentedControl(labels: items.map(\.1), trackingMode: .selectOne, target: nil, action: nil)
            calmSegments(s)
            s.selectedSegment = items.firstIndex { $0.0 == current } ?? 0
            let t = SwitchTarget { _ in set(items[max(s.selectedSegment, 0)].0) }
            s.target = t; s.action = #selector(SwitchTarget.fire(_:))
            objc_setAssociatedObject(s, "t", t, .OBJC_ASSOCIATION_RETAIN)
            return s
        }
        let sw = NSSwitch()
        sw.state = m.back_forward ? .on : .off
        sw.setAccessibilityLabel("Бічні кнопки Назад і Вперед")
        let st = SwitchTarget { on in Prefs.update("mouse") { $0.ui.mouse.back_forward = on } }
        sw.target = st; sw.action = #selector(SwitchTarget.fire(_:))
        objc_setAssociatedObject(sw, "t", st, .OBJC_ASSOCIATION_RETAIN)
        let middle = seg([("newTab", "Тека в новій вкладці"), ("open", "Відкрити"), ("nothing", "Нічого")], m.middle) { v in
            Prefs.update("mouse") { $0.ui.mouse.middle = v }
        }
        let wheel = seg([("scroll", "Гортати вбік"), ("tabs", "Перемикати вкладки")], m.hwheel) { v in Prefs.update("mouse") { $0.ui.mouse.hwheel = v } }
        func row(_ t: String, _ v: NSView, _ hint: String = "") -> NSView {
            let l = label(t, T.ui(13), T.fg)
            let n = NSTextField(wrappingLabelWithString: hint)
            n.font = T.ui(11.5); n.textColor = T.muted; n.preferredMaxLayoutWidth = 300
            let stack = NSStackView(views: [l, v] + (hint.isEmpty ? [] : [n]))
            stack.spacing = 14; stack.alignment = .firstBaseline
            l.widthAnchor.constraint(equalToConstant: 170).isActive = true
            return stack
        }
        func para(_ t: String) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: t)
            l.font = T.ui(11.5); l.textColor = T.muted; l.preferredMaxLayoutWidth = 680
            l.translatesAutoresizingMaskIntoConstraints = false
            return l
        }
        let stack = NSStackView(views: [
            label("Кнопки й колесо", T.ui(13, .semibold), T.fg),
            row("Назад / Вперед", sw, "Бічні кнопки мишки й свайп — у панелі під курсором, як ⌘[ і ⌘]. Logi Options+ шле їх жестом — працює без налаштувань"),
            row("Середня кнопка на рядку", middle),
            row("Колесо під пальцем", wheel, "Горизонтальне колесо збоку мишки"),
            label("Logitech MX Master і Logi Options+", T.ui(13, .semibold), T.fg),
            para("Logi Options+ може перехопити кнопки, перш ніж вони дійдуть до Rustlift. Щоб усе працювало: Logi Options+ → твоя мишка → «Налаштування для програм» (Application-specific settings) → «+» → Rustlift. Back і Forward уже працюють (Logi шле їх жестом «назад/вперед»); колесо під пальцем → «Горизонтальне гортання», якщо тут вибрано «Перемикати вкладки» (зараз воно в тебе крутить гучність). Кнопку жестів (Actions Ring) можна для Rustlift налаштувати на сполучення: жест угору — ⌘K (палітра), униз — ⌘T (нова вкладка), вліво/вправо — ⌘[ / ⌘]."),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 24, bottom: 18, right: 24)
        return stack
    }
}

extension Array {
    mutating func moveItem(from i: Int, to j: Int) {
        guard indices.contains(i) else { return }
        let x = remove(at: i)
        insert(x, at: Swift.min(Swift.max(j > i ? j - 1 : j, 0), count))
    }
}

/// Closure target for AppKit controls.
final class SwitchTarget: NSObject {
    let run: (Bool) -> Void
    init(_ run: @escaping (Bool) -> Void) { self.run = run }
    @objc func fire(_ s: Any?) { run((s as? NSSwitch)?.state == .on || (s as? NSButton)?.state == .on) }
}

/// A round accent sample; the chosen one has a ring.
final class Swatch: Hit {
    let color: NSColor
    let on: Bool
    init(color: NSColor, on: Bool) {
        self.color = color; self.on = on
        super.init(frame: .zero)
        setAccessibilityRole(.radioButton)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 30), heightAnchor.constraint(equalToConstant: 30)])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) {
        if on {
            T.fg.setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5)); ring.lineWidth = 2; ring.stroke()
        }
        color.setFill(); NSBezierPath(ovalIn: bounds.insetBy(dx: 5, dy: 5)).fill()
    }
}

/// A list of switchable rows that can be dragged into a new order (sidebar sections, right-click items).
final class ReorderList: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Row { let id: String; let title: String; let on: Bool; let note: String }
    private var rows: [Row]
    private let table = NSTableView()
    var onToggle: ((String, Bool) -> Void)?
    var onMove: ((Int, Int) -> Void)?
    private static let type = NSPasteboard.PasteboardType("ua.slava.rustlift.settings-row")

    init(rows: [Row]) {
        self.rows = rows
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = T.line.cgColor
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 30
        table.intercellSpacing = .zero
        table.style = .plain
        table.addTableColumn(NSTableColumn(identifier: .init("r")))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.registerForDraggedTypes([Self.type])
        table.draggingDestinationFeedbackStyle = .gap
        table.translatesAutoresizingMaskIntoConstraints = false
        table.setAccessibilityLabel("Перетягни, щоб змінити порядок")
        addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: topAnchor, constant: 4), table.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            table.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), table.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            heightAnchor.constraint(equalToConstant: CGFloat(rows.count) * 30 + 8), widthAnchor.constraint(equalToConstant: 700),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func numberOfRows(in t: NSTableView) -> Int { rows.count }
    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row i: Int) -> NSView? {
        let r = rows[i]
        let v = NSView()
        let grip = symbol("line.3.horizontal", 11, T.off)
        let cb = checkBox(r.title)
        cb.state = r.on ? .on : .off
        cb.attributedTitle = NSAttributedString(string: r.title, attributes: [.font: T.ui(13), .foregroundColor: T.fg])
        cb.translatesAutoresizingMaskIntoConstraints = false
        let tg = SwitchTarget { [weak self] on in self?.onToggle?(r.id, on) }
        cb.target = tg; cb.action = #selector(SwitchTarget.fire(_:))
        objc_setAssociatedObject(cb, "t", tg, .OBJC_ASSOCIATION_RETAIN)
        let n = label(r.note, T.ui(11.5), T.muted)
        [grip, cb, n].forEach(v.addSubview)
        NSLayoutConstraint.activate([
            grip.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 8), grip.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            cb.leadingAnchor.constraint(equalTo: grip.trailingAnchor, constant: 10), cb.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            n.leadingAnchor.constraint(equalTo: cb.trailingAnchor, constant: 12), n.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            n.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -10),
        ])
        return v
    }
    func tableView(_ t: NSTableView, pasteboardWriterForRow i: Int) -> NSPasteboardWriting? {
        let item = NSPasteboardItem()
        item.setString(String(i), forType: Self.type)
        return item
    }
    func tableView(_ t: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        guard info.draggingPasteboard.string(forType: Self.type) != nil else { return [] }
        t.setDropRow(row, dropOperation: .above)
        return .move
    }
    func tableView(_ t: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
        guard let s = info.draggingPasteboard.string(forType: Self.type), let from = Int(s) else { return false }
        rows.moveItem(from: from, to: row)
        t.reloadData()
        onMove?(from, row)
        return true
    }
}

// MARK: selftest and snapshots

/// `--selftest` (T15): a throwaway settings file, projects file and disk registry; nothing real is written.
func settingsSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T15")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    Core.volumesRegistry = dir.appendingPathComponent("volumes.json").path
    let file = dir.appendingPathComponent("settings.json").path
    // 3. A damaged file does not stop the start; changes are saved and read back.
    try? "{\"version\": 2, \"look\": {".write(toFile: file, atomically: true, encoding: .utf8)
    let note = Prefs.load(file)
    let startedClean = Prefs.s == Prefs.defaults && note.contains("пошкоджений")
    let aside = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasPrefix("settings.json.broken-") }
    Prefs.update("look") { $0.look.accent = "teal"; $0.look.theme = "light"; $0.look.font = 15 }
    Prefs.moveSection("disks", before: "favorites", after: false)
    Prefs.load(file)
    let back = Prefs.s.look.accent == "teal" && Prefs.s.look.theme == "light" && Prefs.s.look.font == 15 && Prefs.s.sidebar.first?.id == "disks"
    let lightAccent = T.isLight && T.accent == NSColor(hex: T.hex(T.palette?.accents.first { $0.id == "teal" }?.light ?? ""))
    Prefs.reset("look")
    Prefs.reset("sidebar")
    check("налаштування: зберігаються, пошкоджений файл не ламає старт", startedClean && aside && back && lightAccent && Prefs.s.look == Prefs.defaults.look,
          "пошкоджений → типові \(startedClean), відкладено \(aside), після перезапуску \(back ? "те саме" : "інше"), світлий акцент \(lightAccent)")
    // 1. A switched-off feature: gone from the menu, the palette registry, the right click; no background work.
    let all = Actions.all(nil)
    let gated: [Feature: [String]] = [.dupes: ["tool.dupes"], .changes: ["changes.today", "changes.week"], .shelf: ["shelf.toggle", "shelf.add"],
                                      .media: ["view.media"], .rename: ["rename.batch"], .eject: ["disk.eject"], .space: ["tool.space"]]
    let before = Actions.ids(Actions.buildMenu(all))
    for f in gated.keys { Prefs.set(f, false) }
    let after = Actions.ids(Actions.buildMenu(all))
    let visible = Set(Actions.visible(all).map(\.id))
    let goneMenu = gated.values.flatMap { $0 }.allSatisfy { before.contains($0) && !after.contains($0) && !visible.contains($0) }
    let ch = ChangesController()
    ch.start()
    let noStream = !ch.live.running
    // ffprobe: a pane on a folder with a video probes nothing while «media» is off.
    let vids = dir.appendingPathComponent("Відео")
    try? fm.createDirectory(at: vids, withIntermediateDirectories: true)
    let clip = base.appendingPathComponent("тест.mp4")
    if fm.fileExists(atPath: clip.path) { try? fm.copyItem(at: clip, to: vids.appendingPathComponent("кліп.mp4")) }
    let pane = Pane(start: vids)
    let until = Date().addingTimeInterval(1.5)
    while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    let noProbe = pane.media.isEmpty
    pane.select(paths: [vids.appendingPathComponent("кліп.mp4").path])
    let ctxOff = pane.contextMenu().items.map(\.title)
    Prefs.set(.changes, true); Prefs.set(.media, true); Prefs.set(.shelf, true)
    ch.start()
    let streamBack = ch.live.running
    ch.stop()
    let pane2 = Pane(start: vids)
    let until2 = Date().addingTimeInterval(8)
    while pane2.media.isEmpty, Date() < until2 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    pane2.select(paths: [vids.appendingPathComponent("кліп.mp4").path])
    let ctxOn = pane2.contextMenu().items.map(\.title)
    let probedWhenOn = !pane2.media.isEmpty || !fm.fileExists(atPath: clip.path)
    Prefs.reset("features")
    check("налаштування: вимкнена фішка зникає з меню й не працює у фоні",
          goneMenu && noStream && streamBack && !ch.live.running && noProbe && probedWhenOn && !ctxOff.contains { $0.hasPrefix("Покласти на полицю") } && ctxOn.contains { $0.hasPrefix("Покласти на полицю") },
          "меню без \(gated.count) фішок \(goneMenu), FSEvents вимк/увімк \(noStream ? "нема" : "є")/\(streamBack ? "є" : "нема"), ffprobe вимк \(noProbe ? "не кликався" : "кликався"), правий клік без полиці \(!ctxOff.contains { $0.hasPrefix("Покласти") })")
    // 2. «Прибрати з меню» removes only the entry; the folder stays on disk.
    let favDir = dir.appendingPathComponent("Улюблена тека")
    try? fm.createDirectory(at: favDir, withIntermediateDirectories: true)
    fm.createFile(atPath: favDir.appendingPathComponent("файл.txt").path, contents: Data("x".utf8))
    let other = dir.appendingPathComponent("Друга")
    try? fm.createDirectory(at: other, withIntermediateDirectories: true)
    let lib = LibraryController()
    let pfile = dir.appendingPathComponent("projects.json").path
    lib.loadSync(file: pfile)
    lib.add(folders: [favDir.path, other.path, favDir.path], to: "favorites")
    let added = lib.favorites.map(\.path)
    lib.reorder("favorites", from: 1, to: 0)
    let reordered = lib.favorites.first?.path == other.path
    lib.add(folders: [favDir.path], to: "projects")
    lib.remove("favorites", at: lib.favorites.firstIndex { $0.path == favDir.path } ?? 9)
    lib.remove("projects", at: 0)
    let reread = LibraryController()
    reread.loadSync(file: pfile)
    let stays = fm.fileExists(atPath: favDir.appendingPathComponent("файл.txt").path)
    check("налаштування: прибрана з меню тека лишається на диску", added == [favDir.path, other.path] && reordered && reread.favorites.map(\.path) == [other.path]
          && reread.projects.isEmpty && stays,
          "додано \(added.count) (повтор пропущено), порядок \(reordered ? "змінено" : "ні"), після «Прибрати з меню» в файлі \(reread.favorites.count), тека на диску \(stays ? "є" : "зникла")")
}

/// `--snapshot-settings prefix`: the four tabs (dark, amber), «Вигляд» and a main-window mock-up in the light theme
/// with another accent. Throwaway settings and disk registry; no clicks.
func settingsSnapshot(prefix: String) {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("rustlift-setsnap-\(getpid())")
    defer { try? fm.removeItem(at: base) }
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    Core.volumesRegistry = base.appendingPathComponent("volumes.json").path
    _ = NSApplication.shared
    Prefs.load(base.appendingPathComponent("settings.json").path)
    NSApp.appearance = NSAppearance(named: .darkAqua)
    T.reload()
    func png(_ v: NSView, _ out: String) {
        v.layoutSubtreeIfNeeded(); v.displayIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    }
    Prefs.set(.dupes, false)   // so «Фішки» shows one switched off
    let w = SettingsWindow(app: nil)
    for (i, t) in SettingsWindow.tabs.enumerated() {
        w.show(tab: i)
        w.window?.orderOut(nil)
        png(w.window!.contentView!, "\(prefix)-\(t.0).png")
    }
    Prefs.reset("features")
    Prefs.update("look") { $0.look.theme = "light"; $0.look.accent = "sage" }
    NSApp.appearance = NSAppearance(named: .aqua)
    T.reload()
    w.show(tab: 3)
    w.window?.orderOut(nil)
    png(w.window!.contentView!, "\(prefix)-look-light.png")
    // Main window mock-up: sidebar + two panes on a throwaway folder, light theme.
    let home = base.appendingPathComponent("Робота")
    for d in ["Альфатех", "Демо 512", "Кошториси"] { try? fm.createDirectory(at: home.appendingPathComponent(d), withIntermediateDirectories: true) }
    for f in ["звіт листопад.pdf", "кошторис.xlsx", "нотатки.txt"] { fm.createFile(atPath: home.appendingPathComponent(f).path, contents: Data(repeating: 1, count: 40_000)) }
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
    win.appearance = NSAppearance(named: .aqua)
    let root = Fill(T.bg)
    win.contentView = root
    let side = Sidebar()
    let lib = LibraryController()
    lib.loadSync(file: base.appendingPathComponent("projects.json").path)
    lib.add(folders: [home.path, home.appendingPathComponent("Альфатех").path], to: "favorites")
    side.library = lib
    side.current = home
    let l = Pane(start: home), r = Pane(start: home.appendingPathComponent("Альфатех"))
    l.isActive = true
    [side, l, r].forEach(root.addSubview)
    NSLayoutConstraint.activate([
        side.topAnchor.constraint(equalTo: root.topAnchor), side.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        side.leadingAnchor.constraint(equalTo: root.leadingAnchor), side.widthAnchor.constraint(equalToConstant: 236),
        l.topAnchor.constraint(equalTo: root.topAnchor), l.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        l.leadingAnchor.constraint(equalTo: side.trailingAnchor), l.widthAnchor.constraint(equalToConstant: 520),
        r.topAnchor.constraint(equalTo: root.topAnchor), r.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        r.leadingAnchor.constraint(equalTo: l.trailingAnchor), r.trailingAnchor.constraint(equalTo: root.trailingAnchor),
    ])
    l.select(paths: [home.appendingPathComponent("кошторис.xlsx").path])
    png(root, "\(prefix)-main-light.png")
}

extension SettingsWindow {
    /// «Акаунти» (T21): Google Drive through rclone (sign in again, the favourite Drive folders), Telegram.
    func accountsTab() -> NSView {
        Drive.load()
        func para(_ t: String, _ c: NSColor = T.muted) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: t)
            l.font = T.ui(11.5); l.textColor = c; l.preferredMaxLayoutWidth = 680
            l.translatesAutoresizingMaskIntoConstraints = false
            return l
        }
        let driveState = para("Перевіряю підключення…", T.fg2)
        Task {
            let r = await Drive.check()
            DispatchQueue.main.async { driveState.stringValue = (r.ok ? "✓ " : "✗ ") + r.text; driveState.textColor = r.ok ? T.ok : T.bad }
        }
        let sign = NSButton(title: "Переввійти в Google Drive", target: nil, action: nil)
        sign.bezelStyle = .rounded
        let st = SwitchTarget { _ in
            driveState.stringValue = "Відкриваю сторінку входу Google у Chrome — увійди там, потім повернись сюди…"
            driveState.textColor = T.fg2
            Drive.signIn { ok, text in driveState.stringValue = (ok ? "✓ " : "✗ ") + text; driveState.textColor = ok ? T.ok : T.bad }
        }
        sign.target = st; sign.action = #selector(SwitchTarget.fire(_:))
        objc_setAssociatedObject(sign, "t", st, .OBJC_ASSOCIATION_RETAIN)
        var rows: [NSView] = [
            label("Google Drive", T.ui(13, .semibold), T.fg),
            para("Правий клік на файлах → «Відправити ▸» → «Google Drive…» → вибираєш теку (вікно відкривається біля останньої, улюблені позначені зірочкою). Після вивантаження посилання вже в буфері (кілька файлів у вкладену теку — одне посилання на теку). Вхід через rclone (`gdrive:`; постав його в «Додатково»); Google просить увійти знову приблизно раз на тиждень — тоді ця кнопка."),
            driveState, sign,
            label("Улюблені теки Drive", T.ui(13, .semibold), T.fg),
        ]
        if Drive.state.favorites.isEmpty {
            rows.append(para("Поки нема. У вікні «Вибрати теку на Drive…» натисни «☆ В улюблені» — тека буде позначена зірочкою у вікні вибору."))
        }
        for f in Drive.state.favorites {
            let b = NSButton(title: "Прибрати", target: nil, action: nil); b.bezelStyle = .rounded; b.controlSize = .small
            let t = SwitchTarget { [weak self] _ in Drive.toggleFavorite(f); self?.rebuild() }
            b.target = t; b.action = #selector(SwitchTarget.fire(_:))
            objc_setAssociatedObject(b, "t", t, .OBJC_ASSOCIATION_RETAIN)
            let row = NSStackView(views: [label("★ " + f, T.ui(13), T.fg), b]); row.spacing = 12
            rows.append(row)
        }
        rows.append(label("Telegram", T.ui(13, .semibold), T.fg))
        rows.append(para(Send.telegramApp != nil
            ? "✓ Telegram є. «Відправити ▸ Telegram…» відкриває твій Telegram з файлами, а чат обираєш ти — без ключів і окремого входу."
            : "Telegram не знайдено в «Програмах» — постав Telegram Desktop, і пункт запрацює."))
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 24, bottom: 18, right: 24)
        return stack
    }
}

// T18 «Перший живий клік»: the full path in the address row, column presets, the mouse (Back/Forward, middle
// button, thumb wheel). Settings live in `ui` of settings.json (core `settings.rs`).
import AppKit

// MARK: - full path field

/// The address row as text: ↵ goes there, Esc (or a click away) brings the crumbs back.
final class PathField: NSTextField, NSTextFieldDelegate {
    var onDone: ((String) -> Void)?
    var onCancel: (() -> Void)?
    private var finished = false

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        font = T.mono(11.5)
        textColor = T.fg
        backgroundColor = T.chrome
        drawsBackground = true
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1
        layer?.borderColor = T.accent.cgColor
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingHead
        cell?.isScrollable = true
        delegate = self
        setAccessibilityLabel("Повний шлях")
    }
    required init?(coder: NSCoder) { fatalError() }

    override func becomeFirstResponder() -> Bool { finished = false; return super.becomeFirstResponder() }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { finished = true; onDone?(stringValue); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) { finished = true; onCancel?(); return true }
        return false
    }
    /// Clicked somewhere else: the crumbs come back, nothing is opened.
    func controlTextDidEndEditing(_ n: Notification) {
        guard !finished else { return }
        finished = true
        DispatchQueue.main.async { [weak self] in self?.onCancel?() }
    }
}

// MARK: - columns and presets

enum Columns {
    static let titles: [(String, String)] = [("name", "Назва"), ("mtime", "Змінено"), ("kind", "Тип"), ("size", "Розмір"),
                                             ("dur", "Трив."), ("res", "Кадр"), ("fps", "fps"), ("codec", "Кодек")]
    static let right: Set<String> = ["size", "dur", "fps"]
    static let media: Set<String> = ["dur", "res", "fps", "codec"]
    static let builtIn = ["Звичайний", "Відео"]
    static func title(_ id: String) -> String { titles.first { $0.0 == id }?.1 ?? id }

    static var current: ColPreset { preset(for: nil) }

    /// The preset a pane shows: its own choice (each pane has one, T23.2), else the default for new panes.
    static func name(for pane: Pane?) -> String {
        if let n = pane?.presetName, Prefs.s.ui.presets.contains(where: { $0.name == n }) { return n }
        return Prefs.s.ui.preset
    }

    static func preset(for pane: Pane?) -> ColPreset {
        let u = Prefs.s.ui, n = name(for: pane)
        return u.presets.first { $0.name == n } ?? u.presets.first ?? ColPreset(name: "Звичайний", cols: [])
    }

    /// Main-window panes (and torn-off ones) whose own preset is `name`.
    private static func panes(using name: String) -> [Pane] {
        ((NSApp.delegate as? AppDelegate)?.allPanes ?? []).filter { $0.presetName == name }
    }

    /// Changes a pane's preset (order and widths from the table, or one column shown/hidden).
    static func store(order: [String], widths: [String: Int], pane: Pane? = nil) {
        let target = name(for: pane)
        Prefs.update("columns") { s in
            guard let i = s.ui.presets.firstIndex(where: { $0.name == target }) else { return }
            let old = s.ui.presets[i].cols
            s.ui.presets[i].cols = order.compactMap { id in
                guard var c = old.first(where: { $0.id == id }) else { return nil }
                if let w = widths[id], w >= 30 { c.width = w }
                return c
            }
        }
    }

    static func toggle(_ id: String, pane: Pane? = nil) {
        guard id != "name" else { return }
        let target = name(for: pane)
        Prefs.update("columns") { s in
            guard let i = s.ui.presets.firstIndex(where: { $0.name == target }),
                  let j = s.ui.presets[i].cols.firstIndex(where: { $0.id == id }) else { return }
            s.ui.presets[i].cols[j].shown.toggle()
        }
    }

    /// A preset for one pane (the one right-clicked); it also becomes the default for new panes. Without a pane —
    /// the default only (panes that chose their own keep it).
    static func choose(_ name: String, pane: Pane? = nil) {
        pane?.presetName = name
        Prefs.update("columns") { $0.ui.preset = name }
    }

    /// A copy of the current preset under a new name, which becomes current. Returns false for a taken or empty name.
    @discardableResult
    static func saveAs(_ name: String, pane: Pane? = nil) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !Prefs.s.ui.presets.contains(where: { $0.name == n }) else { return false }
        let copy = ColPreset(name: n, cols: preset(for: pane).cols)
        pane?.presetName = n
        Prefs.update("columns") { $0.ui.presets.append(copy); $0.ui.preset = n }
        return true
    }

    @discardableResult
    static func rename(_ old: String, to name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !builtIn.contains(old), !n.isEmpty, !Prefs.s.ui.presets.contains(where: { $0.name == n }) else { return false }
        for p in panes(using: old) { p.presetName = n }
        Prefs.update("columns") { s in
            guard let i = s.ui.presets.firstIndex(where: { $0.name == old }) else { return }
            s.ui.presets[i].name = n
            if s.ui.preset == old { s.ui.preset = n }
        }
        return true
    }

    static func remove(_ name: String) {
        guard !builtIn.contains(name) else { return }
        for p in panes(using: name) { p.presetName = "Звичайний" }
        Prefs.update("columns") { s in
            s.ui.presets.removeAll { $0.name == name }
            if s.ui.preset == name { s.ui.preset = "Звичайний" }
        }
    }

    /// A built-in preset back to how it shipped.
    static func resetBuiltIn(_ name: String) {
        guard let d = Prefs.defaults.ui.presets.first(where: { $0.name == name }) else { return }
        Prefs.update("columns") { s in
            if let i = s.ui.presets.firstIndex(where: { $0.name == name }) { s.ui.presets[i] = d }
        }
    }

    /// Asks a name (a sheet over `window`; tests set `answer`).
    static var answer: ((String, String) -> String?)?
    static func ask(_ title: String, _ initial: String, window: NSWindow?, done: @escaping (String) -> Void) {
        if let answer { if let r = answer(title, initial) { done(r) }; return }
        guard let window else { return }
        askName(title: title, initial: initial, in: window, done: done)
    }

    static func menu(window: NSWindow?, pane: Pane? = nil) -> NSMenu {
        let m = NSMenu()
        let cur = preset(for: pane)
        let head = NSMenuItem(title: "Пресети колонок", action: nil, keyEquivalent: ""); head.isEnabled = false
        m.addItem(head)
        for p in Prefs.s.ui.presets {
            let i = ClosureItem(title: p.name, key: "") { [weak pane] in choose(p.name, pane: pane) }
            i.state = p.name == cur.name ? .on : .off
            m.addItem(i)
        }
        m.addItem(.separator())
        let colsHead = NSMenuItem(title: "Колонки в «\(cur.name)»", action: nil, keyEquivalent: ""); colsHead.isEnabled = false
        m.addItem(colsHead)
        for c in cur.cols where c.id != "name" {
            if media.contains(c.id) && !Prefs.on(.media) { continue }
            let i = ClosureItem(title: title(c.id), key: "") { [weak pane] in toggle(c.id, pane: pane) }
            i.state = c.shown ? .on : .off
            m.addItem(i)
        }
        m.addItem(.separator())
        m.addItem(ClosureItem(title: "Зберегти як новий пресет…", key: "") {
            ask("Назва нового пресета колонок", cur.name == "Звичайний" ? "Мій" : "\(cur.name) 2", window: window) { [weak pane] n in
                if !saveAs(n, pane: pane) { (NSApp.delegate as? AppDelegate)?.showError("Пресет «\(n)» уже є — дай іншу назву") }
            }
        })
        if builtIn.contains(cur.name) {
            m.addItem(ClosureItem(title: "Повернути «\(cur.name)» як було", key: "") { resetBuiltIn(cur.name) })
        } else {
            m.addItem(ClosureItem(title: "Перейменувати «\(cur.name)»…", key: "") {
                ask("Нова назва пресета", cur.name, window: window) { n in
                    if !rename(cur.name, to: n) { (NSApp.delegate as? AppDelegate)?.showError("Не вийшло: назва порожня або вже зайнята") }
                }
            })
            m.addItem(ClosureItem(title: "Видалити «\(cur.name)»", key: "") { remove(cur.name) })
        }
        let hint = NSMenuItem(title: "Порядок — перетягни заголовок; ширина — тягни межу (подвійний клік — за змістом)", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(.separator())
        m.addItem(hint)
        return m
    }
}

// MARK: - mouse

/// Back/Forward side buttons, the middle button and the horizontal (thumb) wheel, for the pane under the pointer.
/// Logi Options+ may turn these into keystrokes or volume before they reach us; then ⌘[ / ⌘] still work.
enum Mouse {
    private static var wheel: CGFloat = 0
    private static var wheelAt = Date.distantPast

    static func install(_ app: AppDelegate) {
        NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown]) { [weak app] e in
            guard let app, handle(button: e.buttonNumber, at: e.locationInWindow, in: e.window, app: app) else { return e }
            return nil
        }
        // Logi Options+ sends Back/Forward of the MX Master as the macOS «swipe» gesture (OSX_GESTURE_BACK), not as
        // buttons 3/4 — like a trackpad swipe between pages. Same for the pane under the pointer.
        NSEvent.addLocalMonitorForEvents(matching: [.swipe]) { [weak app] e in
            guard let app, let pane = app.pane(at: e.locationInWindow, in: e.window), swipe(deltaX: e.deltaX, pane: pane, activate: { app.paneActivated(pane) }) else { return e }
            return nil
        }
        NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak app] e in
            guard let app, Prefs.s.ui.mouse.hwheel == "tabs", !e.hasPreciseScrollingDeltas,
                  abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY), let pane = app.pane(at: e.locationInWindow, in: e.window) else { return e }
            // Notches add up; one tab per ~1 notch, and a burst never skips past more than one tab at a time.
            if Date().timeIntervalSince(wheelAt) > 0.35 { wheel = 0 }
            wheelAt = Date()
            wheel += e.scrollingDeltaX
            if abs(wheel) >= 1 { pane.stepTab(wheel > 0 ? -1 : 1); wheel = 0 }
            return nil
        }
    }

    /// A swipe (Logi Back/Forward, trackpad «swipe between pages»): positive deltaX = back, negative = forward.
    @discardableResult
    static func swipe(deltaX: CGFloat, pane: Pane, activate: () -> Void = {}) -> Bool {
        guard Prefs.s.ui.mouse.back_forward, deltaX != 0 else { return false }
        activate()
        if deltaX > 0 { pane.back() } else { pane.forward() }
        return true
    }

    /// 2 = middle, 3 = Back, 4 = Forward. Returns true when used.
    @discardableResult
    static func handle(button: Int, at p: NSPoint, in w: NSWindow?, app: AppDelegate) -> Bool {
        guard let pane = app.pane(at: p, in: w) else { return false }
        return handle(button: button, at: p, pane: pane) { app.paneActivated(pane) }
    }

    static func handle(button: Int, at p: NSPoint, pane: Pane, activate: () -> Void = {}) -> Bool {
        let m = Prefs.s.ui.mouse
        switch button {
        case 3 where m.back_forward: activate(); pane.back(); return true
        case 4 where m.back_forward: activate(); pane.forward(); return true
        case 2:
            guard m.middle != "nothing", let e = pane.entry(atWindowPoint: p) else { return false }
            activate()
            if m.middle == "newTab" { pane.openInNewTab(e) } else { pane.select(paths: [e.path]); pane.openSelection() }
            return true
        default: return false
        }
    }
}

extension AppDelegate {
    /// Both panes of the main window (and, from T19, of torn-off windows).
    var allPanes: [Pane] { [left, right].compactMap { $0 } + TabDrag.windows.flatMap(\.panes) }

    /// The file pane under a point of a window (main window or a torn-off one).
    func pane(at p: NSPoint, in w: NSWindow?) -> Pane? {
        guard let w, let v = w.contentView?.hitTest(w.contentView!.convert(p, from: nil)) else { return nil }
        var cur: NSView? = v
        while let c = cur { if let pane = c as? Pane { return pane }; cur = c.superview }
        return nil
    }
}

// MARK: - selftest (T18)

func t18Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T18")
    let sub = dir.appendingPathComponent("Кліпи й фото")
    try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
    for f in ["кошторис.pdf", "лого.png"] { fm.createFile(atPath: dir.appendingPathComponent(f).path, contents: Data(repeating: 1, count: 2000)) }
    Prefs.load(dir.appendingPathComponent("settings.json").path)
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    let pane = Pane(start: dir)
    w.contentView = pane
    pane.frame = w.contentView!.bounds
    pane.load()
    w.layoutIfNeeded()

    // 2. Full path: a click on the empty part of the address row shows it, selected; ↵ on a typed path goes there.
    pane.showPathField()
    let ed = pane.pathField.currentEditor()
    let shown = !pane.pathField.isHidden && pane.pathField.stringValue == dir.path
    let selected = ed?.selectedRange.length == (dir.path as NSString).length
    pane.pathField.onDone?(sub.path)
    let went = pane.tab.url.standardizedFileURL.path == sub.standardizedFileURL.path && pane.pathField.isHidden
    pane.showPathField()
    pane.pathField.onDone?("/нема/такого/шляху")
    let stayed = pane.tab.url.standardizedFileURL.path == sub.standardizedFileURL.path
    pane.showPathField()
    pane.pathField.onDone?(dir.appendingPathComponent("лого.png").path)
    let fileSel = pane.tab.url.standardizedFileURL.path == dir.standardizedFileURL.path && pane.selectedEntries().map(\.name) == ["лого.png"]
    pane.showPathField(); pane.pathField.onCancel?()
    check("адреса: клік на порожньому — повний шлях, уже виділений; ↵ на шляху теки чи файлу, нісенітниця не ламає", shown && selected && went && stayed && fileSel && pane.pathField.isHidden,
          "показ \(shown), виділено \(selected), перехід \(went), нісенітниця \(stayed), файл \(fileSel)")

    // 4. Columns: compact by default, no empty media columns, presets save/rename/delete, order survives a restart.
    func visible(_ p: Pane) -> [String] { p.tableColumnsForTest.filter { !$0.isHidden }.map(\.identifier.rawValue) }
    let plain = visible(pane)
    let sizeW = pane.tableColumnsForTest.first { $0.identifier.rawValue == "size" }?.width ?? 999
    let clip = dir.appendingPathComponent("кліп.mp4").path
    let ff = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { fm.isExecutableFile(atPath: $0) }
    if let ff {
        let pr = Process()
        pr.executableURL = URL(fileURLWithPath: ff)
        pr.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=160x120:rate=25:duration=1", "-pix_fmt", "yuv420p", clip]
        try? pr.run(); pr.waitUntilExit()
    }
    pane.load()
    let plainWithVideo = visible(pane)
    Columns.choose("Відео")
    pane.applyColumns()
    let video = visible(pane)
    Columns.answer = { _, _ in "Монтаж" }
    _ = Columns.saveAs("Монтаж")
    Columns.toggle("codec")
    let taken = !Columns.saveAs("Відео")
    Columns.rename("Монтаж", to: "Монтаж 4K")
    pane.applyColumns()
    let withCodec = visible(pane).contains("codec")
    // A header dragged by hand goes into the preset and comes back after a restart.
    if let from = pane.tableColumnsForTest.firstIndex(where: { $0.identifier.rawValue == "size" }) { pane.moveColumnForTest(from, to: 1) }
    Prefs.load(Prefs.file)
    let reopened = Columns.current
    let order = reopened.cols.filter(\.shown).map(\.id)
    // T18.1: «Назва» keeps the width it was given — saving a preset or a wider window does not stretch it.
    pane.tableColumnsForTest.first { $0.identifier.rawValue == "name" }?.width = 260
    _ = Columns.saveAs("Вузька назва")
    w.setContentSize(NSSize(width: 1400, height: 500)); pane.frame = w.contentView!.bounds; w.layoutIfNeeded()
    pane.applyColumns()
    let nameW = pane.tableColumnsForTest.first { $0.identifier.rawValue == "name" }?.width ?? 0
    Prefs.load(Prefs.file)
    let nameKept = nameW == 260 && Columns.current.cols.first { $0.id == "name" }?.width == 260
    check("колонки: ширина «Назви» тримається після збереження пресета й ширшого вікна (не розтягується сама)", nameKept,
          "Назва \(Int(nameW)) pt, у пресеті \(Columns.current.cols.first { $0.id == "name" }?.width ?? 0)")
    Columns.remove("Вузька назва")
    Columns.choose("Монтаж 4K")
    let builtInSafe = !Columns.rename("Звичайний", to: "Інший")
    Columns.remove("Монтаж 4K")
    let removed = Prefs.s.ui.preset == "Звичайний" && !Prefs.s.ui.presets.contains { $0.name == "Монтаж 4K" }
    let menu = Columns.menu(window: nil).items.map(\.title)
    Columns.answer = nil
    check("колонки: типово Назва·Змінено·Тип·Розмір (Розмір вузький), відео-колонки лише в «Відео» і лише де є відео, Кодек прихований",
          plain == ["name", "mtime", "kind", "size"] && sizeW <= 70 && plainWithVideo == plain && video.contains("dur") && video.contains("fps") && !video.contains("codec"),
          "звичайний \(plain) (Розмір \(Int(sizeW))), з відео \(plainWithVideo), «Відео» \(video)")
    check("колонки: пресети — зберегти, вибрати, перейменувати, видалити; порядок і показ пам'ятаються після перезапуску; вбудовані не перейменовуються",
          withCodec && taken && reopened.name == "Монтаж 4K" && order.prefix(2) == ["name", "size"] && builtInSafe && removed
            && menu.contains("Зберегти як новий пресет…") && menu.contains("Відео"),
          "кодек \(withCodec), «Відео» зайнята \(taken), після перезапуску «\(reopened.name)» \(order), меню \(menu.count) рядків")

    // 3. Mouse: Back/Forward buttons go back and forward in the pane under the pointer; middle opens a folder in a new tab.
    pane.go(sub)
    let tabsBefore = pane.tabs.count
    _ = Mouse.handle(button: 3, at: .zero, pane: pane)
    let back = pane.tab.url.standardizedFileURL.path == dir.standardizedFileURL.path
    _ = Mouse.handle(button: 4, at: .zero, pane: pane)
    let fwd = pane.tab.url.standardizedFileURL.path == sub.standardizedFileURL.path
    // Logi Options+ «OSX_GESTURE_BACK/FORWARD» = swipe events.
    Mouse.swipe(deltaX: 1, pane: pane)
    let swipeBack = pane.tab.url.standardizedFileURL.path == dir.standardizedFileURL.path
    Mouse.swipe(deltaX: -1, pane: pane)
    let swipeFwd = pane.tab.url.standardizedFileURL.path == sub.standardizedFileURL.path
    check("мишка: Back/Forward MX Master через Logi Options+ (жест-свайп) — назад і вперед", swipeBack && swipeFwd, "назад \(swipeBack), вперед \(swipeFwd)")
    _ = Mouse.handle(button: 3, at: .zero, pane: pane)
    pane.load()
    w.layoutIfNeeded()
    let rowPoint = pane.windowPointForTest(name: "Кліпи й фото")
    let middle = rowPoint.map { Mouse.handle(button: 2, at: $0, pane: pane) } ?? false
    let newTab = pane.tabs.count == tabsBefore + 1 && pane.tabs[pane.tabIndex + 1].url.lastPathComponent == "Кліпи й фото"
    Prefs.update("mouse") { $0.ui.mouse.back_forward = false; $0.ui.mouse.middle = "nothing" }
    let off = !Mouse.handle(button: 3, at: .zero, pane: pane) && !(rowPoint.map { Mouse.handle(button: 2, at: $0, pane: pane) } ?? true)
    pane.stepTab(1)
    let stepped = pane.tabIndex == 1
    check("мишка: Назад/Вперед у панелі під курсором, середня — тека в новій вкладці, колесо гортає вкладки, вимикається в ⌘,",
          back && fwd && middle && newTab && off && stepped,
          "назад \(back), вперед \(fwd), середня \(middle) → вкладка \(newTab), вимкнено \(off), колесо \(stepped)")
    w.close()
}

/// `--snapshot-t18 prefix`: a pane with the full path shown, and the same folder in the «Відео» preset; no clicks.
func t18Snapshot(prefix: String) {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("rustlift-t18snap-\(getpid())")
    defer { try? fm.removeItem(at: base) }
    let dir = base.appendingPathComponent("fw2026 (3)")
    try? fm.createDirectory(at: dir.appendingPathComponent("Кліпи"), withIntermediateDirectories: true)
    for i in 1...6 { fm.createFile(atPath: dir.appendingPathComponent(String(format: "Alfatech Sitku_2026-%02d.jpg", i)).path, contents: Data(repeating: 1, count: 240_000 + i * 9000)) }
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
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 330), styleMask: [.borderless], backing: .buffered, defer: false)
    w.appearance = NSAppearance(named: .darkAqua)
    let pane = Pane(start: dir)
    w.contentView = pane
    pane.load()
    png(pane, "\(prefix)-columns.png")
    pane.showPathField()
    png(pane, "\(prefix)-path.png")
}

// MARK: - context menu: keys and icons (T20)

/// A menu item whose shortcut shows on the right, the Mac way («⌘⇧C», «⌘↓», «F5»), instead of «(F5)» in the title.
func keyedItem(_ title: String, _ label: String, tip: String? = nil, action: @escaping () -> Void) -> ClosureItem {
    let (key, mods) = parseKey(label)
    let i = ClosureItem(title: title, key: key, action: action)
    i.keyEquivalentModifierMask = mods
    i.toolTip = tip
    return i
}

/// «⌘⇧R» → ("r", [.command, .shift]); «⌘↓» → down arrow; «F5» → the F5 key; «⌘⌫» → backspace.
func parseKey(_ label: String) -> (String, NSEvent.ModifierFlags) {
    var mods: NSEvent.ModifierFlags = []
    var rest = Substring(label)
    let marks: [(Character, NSEvent.ModifierFlags)] = [("⌃", .control), ("⌥", .option), ("⇧", .shift), ("⌘", .command)]
    while let c = rest.first, let m = marks.first(where: { $0.0 == c }) { mods.insert(m.1); rest = rest.dropFirst() }
    let r = String(rest)
    func ch(_ k: Int) -> String { String(Character(UnicodeScalar(k)!)) }
    switch r {
    case "": return ("", [])
    case "↓": return (ch(NSDownArrowFunctionKey), mods)
    case "↑": return (ch(NSUpArrowFunctionKey), mods)
    case "⌫": return (ch(NSBackspaceCharacter), mods)
    case "↵": return ("\r", mods)
    default:
        if r.hasPrefix("F"), let n = Int(r.dropFirst()), (1...19).contains(n) { return (ch(NSF1FunctionKey + n - 1), mods) }
        return (r.lowercased(), mods)
    }
}

/// SF Symbols next to the right-click items, like Finder's own menu.
enum CtxIcons {
    static let byID: [String: String] = [
        "open": "arrow.up.forward.app", "finder": "folder", "copyPath": "link", "info": "info.circle", "copyOther": "doc.on.doc", "moveOther": "arrow.right.doc.on.clipboard",
        "rename": "pencil", "rename.batch": "pencil.and.list.clipboard", "rename.windows": "wrench.and.screwdriver", "convert": "arrow.triangle.2.circlepath",
        "archive.zip": "archivebox", "archive.encrypt": "lock", "archive.extract": "shippingbox", "archive.extractHere": "shippingbox", "archive.extractOther": "shippingbox",
        "archive.browse": "folder.badge.questionmark", "newFolderWith": "folder.badge.plus", "shelf": "tray.and.arrow.down", "addSidebar": "sidebar.left", "send": "paperplane", "trash": "trash", "shelfRemove": "tray.and.arrow.up",
    ]
    static func apply(_ item: NSMenuItem, id: String) {
        guard item.image == nil else { return }
        let key = item.identifier?.rawValue ?? id
        guard let name = byID[key] ?? byID[id] else { return }
        item.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    }
}

// MARK: - selftest (T20)

func t20Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T20")
    try? fm.createDirectory(at: dir.appendingPathComponent("Тека проєкту"), withIntermediateDirectories: true)
    fm.createFile(atPath: dir.appendingPathComponent("фото.jpg").path, contents: Data("x".utf8))
    Prefs.load(dir.appendingPathComponent("settings.json").path)

    // 8. Folding: a folded section keeps only its header (with a chevron), and stays folded after a restart.
    let side = Sidebar()
    side.frame = NSRect(x: 0, y: 0, width: 236, height: 2000)
    let lib = LibraryController()
    lib.loadSync(file: dir.appendingPathComponent("projects.json").path)
    side.library = lib
    func rows(_ s: Sidebar) -> Int { s.subviewsDeep.filter { $0 is DragHit }.count }
    let open = rows(side)
    Sidebar.toggleFold("trash")
    Sidebar.toggleFold("tools")
    side.refresh()
    let folded = rows(side)
    Prefs.load(Prefs.file)
    let kept = Sidebar.folded("trash") && Sidebar.folded("tools")
    Sidebar.toggleFold("tools")
    side.refresh()
    let reopened = rows(side)
    check("бічне меню: розділ згортається кліком на заголовку, стан пам'ятається після перезапуску", folded < open && reopened > folded && kept && !Sidebar.folded("tools"),
          "рядків \(open) → згорнуто \(folded) → розгорнуто «Огляд» \(reopened)")

    // «Додати в бічне меню» on a folder adds it to «Улюблені»; the folder itself does not change.
    let app = NSApp.delegate as? AppDelegate
    let pane = Pane(start: dir)
    pane.load()
    pane.select(paths: [dir.appendingPathComponent("Тека проєкту").path])
    let m = pane.contextMenu()
    let titles = m.items.map(\.title)
    let hasAdd = titles.contains("Додати в бічне меню")
    pane.select(paths: [dir.appendingPathComponent("фото.jpg").path])
    let fileMenu = pane.contextMenu().items
    let noAddOnFile = !fileMenu.map(\.title).contains("Додати в бічне меню")
    _ = app

    // 9. Mac keys on the right (⌘⇧C / ⌘⇧X / ⌘R), F-keys still work, icons like Finder, one «Стиснути в zip».
    func item(_ t: String) -> NSMenuItem? { fileMenu.first { $0.title == t } }
    let copy = item("Копіювати в іншу панель"), move = item("Перенести в іншу панель"), ren = item("Перейменувати")
    let keys = copy?.keyEquivalent == "c" && copy?.keyEquivalentModifierMask == [.command, .shift]
        && move?.keyEquivalent == "x" && move?.keyEquivalentModifierMask == [.command, .shift]
        && ren?.keyEquivalent == "r" && ren?.keyEquivalentModifierMask == [.command]
    let real = fileMenu.filter { !$0.isSeparatorItem }
    let withIcons = real.filter { $0.image != nil }.count
    let zip = real.contains { $0.title == "Стиснути в zip" && $0.submenu == nil } && !real.contains { $0.title.contains("7z") || $0.title.contains("(F") }
    let reg = Actions.all(nil)
    let mainKeys = reg.first { $0.id == "file.copyOther" }?.keyLabel == "⇧⌘C" && reg.first { $0.id == "file.moveOther" }?.keyLabel == "⇧⌘X"
        && reg.first { $0.id == "file.rename" }?.keyLabel == "⌘R"
    let parsed = parseKey("F5").0 == String(Character(UnicodeScalar(NSF5FunctionKey)!)) && parseKey("⌘⇧R") == ("r", [.command, .shift])
    let palette7z = Archive.actions(for: [dir.appendingPathComponent("фото.jpg")], in: pane).contains { $0.id == "archive.7z" }
    check("правий клік: ⌘⇧C / ⌘⇧X / ⌘R праворуч (F5/F6/F2 лишились), іконки біля пунктів, «Стиснути в zip» без вибору, 7z — у палітрі; теці — «Додати в бічне меню»",
          keys && mainKeys && parsed && withIcons == real.count && zip && palette7z && hasAdd && noAddOnFile,
          "клавіші \(keys)/\(mainKeys), іконок \(withIcons) з \(real.count), zip \(zip), 7z у палітрі \(palette7z), додати \(hasAdd)/\(noAddOnFile)")
}

extension NSView {
    var subviewsDeep: [NSView] { subviews + subviews.flatMap(\.subviewsDeep) }
}

// MARK: - double click on the top bar (T22)

/// A double click on an empty spot of the top bar does what macOS is set to (System Settings → Desktop & Dock →
/// «Double-click a window's title bar to»): zoom (default), minimize, or nothing — like every other app.
enum TitleBarClick {
    static func action() -> String {
        let d = UserDefaults.standard
        if let a = d.string(forKey: "AppleActionOnDoubleClick") { return a }
        return d.bool(forKey: "AppleMiniaturizeOnDoubleClick") ? "Minimize" : "Maximize"
    }

    /// Is this click on empty top bar (not a button, field or tab)?
    static func isEmptyBar(_ e: NSEvent, in w: NSWindow, barHeight: CGFloat = 54) -> Bool {
        guard let content = w.contentView, e.locationInWindow.y > content.bounds.height - barHeight else { return false }
        let hit = (w.contentView?.superview ?? content).hitTest(e.locationInWindow)
        var v = hit
        while let x = v {
            if x is NSControl || x is Hit || x is NSTextView || x is TabStrip { return false }
            v = x.superview
        }
        return true
    }

    static func perform(on w: NSWindow) {
        switch action() {
        case "Minimize": w.miniaturize(nil)
        case "None": break
        default: w.zoom(nil)
        }
    }

    static func install() {
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { e in
            guard e.clickCount == 2, let w = e.window, w is MainWindow || w is TornWindow, isEmptyBar(e, in: w) else { return e }
            perform(on: w)
            return nil
        }
    }
}

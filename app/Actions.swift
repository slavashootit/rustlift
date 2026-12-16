// One registry of actions (T15): the main menu, the toolbar and the ⌘K palette (T17) are all built from it.
// Every action knows its feature; a switched-off feature's actions are nowhere.
import AppKit

struct Act {
    let id: String
    let title: String
    /// Main menu it lives in ("Файл", "Перехід"…), "" = palette only.
    var menu: String
    var key = ""
    var mods: NSEvent.ModifierFlags = [.command]
    var feature: Feature?
    /// SF Symbol when it can be a toolbar button.
    var icon: String?
    var run: () -> Void = {}

    init(id: String, title: String, menu: String, sc: (String, NSEvent.ModifierFlags) = ("", []), feature: Feature? = nil, icon: String? = nil,
         run: @escaping () -> Void = {}) {
        self.id = id; self.title = title; self.menu = menu; key = sc.0; mods = sc.1; self.feature = feature; self.icon = icon; self.run = run
    }

    var isSeparator: Bool { id == "-" }
    static func sep(_ menu: String) -> Act { Act(id: "-", title: "", menu: menu) }

    /// «⌘⇧B» for the palette.
    var keyLabel: String {
        guard !key.isEmpty else { return "" }
        var s = ""
        if mods.contains(.control) { s += "⌃" }
        if mods.contains(.option) { s += "⌥" }
        if mods.contains(.shift) { s += "⇧" }
        if mods.contains(.command) { s += "⌘" }
        let names: [String: String] = [String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)): "↑", String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)): "↓",
                                       String(Character(UnicodeScalar(NSBackspaceCharacter)!)): "⌫"]
        return s + (names[key] ?? key.uppercased())
    }
}

/// A right-click menu entry (the order and «show» come from the settings).
struct CtxItem { let id: String; let title: String; let feature: Feature?; let group: Int }

enum Actions {
    static let menus = ["Rustlift", "Файл", "Редагування", "Вигляд", "Перехід"]

    static let context: [CtxItem] = [
        CtxItem(id: "open", title: "Відкрити", feature: nil, group: 0),
        CtxItem(id: "finder", title: "Показати у Finder", feature: nil, group: 0),
        CtxItem(id: "copyPath", title: "Копіювати шлях", feature: nil, group: 0),
        CtxItem(id: "info", title: "Інформація (⌘I)", feature: nil, group: 0),
        CtxItem(id: "send", title: "Відправити ▸ Telegram, Google Drive", feature: nil, group: 0),
        CtxItem(id: "newFolderWith", title: "Нова тека з виділеним (⌃⌘N)", feature: nil, group: 1),
        CtxItem(id: "copyOther", title: "Копіювати в іншу панель (⌘⇧C, F5)", feature: nil, group: 1),
        CtxItem(id: "moveOther", title: "Перенести в іншу панель (⌘⇧X, F6)", feature: nil, group: 1),
        CtxItem(id: "rename", title: "Перейменувати (⌘R, F2)", feature: nil, group: 1),
        CtxItem(id: "batchRename", title: "Перейменувати пачкою, лікування назв", feature: .rename, group: 1),
        CtxItem(id: "archive", title: "Архіви: стиснути, розпакувати", feature: .archives, group: 2),
        CtxItem(id: "convert", title: "Перетворити ▸", feature: .convert, group: 3),
        CtxItem(id: "shelf", title: "Покласти на полицю", feature: .shelf, group: 3),
        CtxItem(id: "addSidebar", title: "Додати теку в бічне меню", feature: nil, group: 3),
        CtxItem(id: "trash", title: "У Кошик", feature: nil, group: 4),
    ]

    /// Toolbar ids → the action behind each button (special: viewmode, search, spacers).
    static let toolbarAct: [String: String] = [
        "back": "nav.back", "forward": "nav.forward", "jump": "nav.jump", "shelf": "shelf.toggle", "newfolder": "file.newFolder",
        "home": "go.home", "space": "tool.space", "dupes": "tool.dupes", "changes": "changes.today", "eject": "disk.eject", "panes": "view.panes",
        "settings": "app.settings",
    ]
    static let toolbarNames: [String: String] = [
        "viewmode": "Вид (список, медіа, плитка)", "search": "Пошук і помічник", "space.fixed": "Проміжок", "space.flexible": "Гнучкий проміжок",
    ]
    static func toolbarFeature(_ id: String) -> Feature? {
        switch id {
        case "shelf": return .shelf
        case "space": return .space
        case "dupes": return .dupes
        case "changes": return .changes
        case "eject": return .eject
        default: return nil
        }
    }

    // swiftlint:disable:next function_body_length
    static func all(_ app: AppDelegate?) -> [Act] {
        weak let a = app
        let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        let del = String(Character(UnicodeScalar(NSBackspaceCharacter)!))
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            Act(id: "app.about", title: "Про Rustlift", menu: "Rustlift", run: { NSApp.orderFrontStandardAboutPanel(nil) }),
            Act(id: "app.update", title: "Перевірити оновлення…", menu: "Rustlift", run: { MainActor.assumeIsolated { a?.checkForUpdates() } }),
            Act.sep("Rustlift"),
            Act(id: "app.settings", title: "Налаштування…", menu: "Rustlift", sc: (",", [.command]), icon: "gearshape", run: { a?.showSettings() }),
            Act.sep("Rustlift"),
            Act(id: "app.hide", title: "Сховати Rustlift", menu: "Rustlift", sc: ("h", [.command]), run: { NSApp.hide(nil) }),
            Act(id: "app.quit", title: "Вийти з Rustlift", menu: "Rustlift", sc: ("q", [.command]), run: { NSApp.terminate(nil) }),

            Act(id: "tab.new", title: "Нова вкладка", menu: "Файл", sc: ("t", [.command]), run: { a?.active.newTab() }),
            Act(id: "tab.close", title: "Закрити вкладку", menu: "Файл", sc: ("w", [.command]), run: {
                // In a secondary window ⌘W closes that window, not a tab of the main one.
                // In the main window: the active tab; on a pane's last tab Rustlift hides (⌘H), it doesn't quit (T23.1).
                if let k = NSApp.keyWindow, k !== a?.window { k.performClose(nil) }
                else if let p = a?.active, p.tabs.count > 1 { p.closeTab() }
                else { NSApp.hide(nil) }
            }),
            Act.sep("Файл"),
            Act(id: "search.focus", title: "Знайти на всіх дисках", menu: "Файл", sc: ("f", [.command]), run: { a?.jump.hide(); a?.search.focus() }),
            Act(id: "tool.space", title: "Місце на дисках", menu: "Файл", sc: ("m", [.command, .shift]), feature: .space, icon: "chart.pie", run: { a?.showSpace() }),
            Act(id: "tool.dupes", title: "Дублікати на всіх дисках", menu: "Файл", sc: ("d", [.command, .option]), feature: .dupes, icon: "square.on.square", run: { a?.showDupes() }),
            Act(id: "search.save", title: "Зберегти як розумну теку", menu: "Файл", sc: ("s", [.command]), run: {
                guard let a else { return }
                if a.search.canSave { a.search.saveCurrent() } else { a.search.focus() }
            }),
            Act(id: "fav.add", title: "Додати теку в улюблені", menu: "Файл", sc: ("t", [.command, .control]), icon: "star", run: { a?.library.addCurrentFolder() }),
            Act(id: "fav.forklift", title: "Взяти улюблені з ForkLift", menu: "Файл", run: { a?.library.importForkLift() }),
            Act(id: "disk.eject", title: "Безпечно вийняти диск", menu: "Файл", sc: ("e", [.command]), feature: .eject, icon: "eject", run: { a?.ejectCurrent() }),
            Act(id: "shelf.add", title: "Покласти на полицю", menu: "Файл", sc: ("b", [.command]), feature: .shelf, run: { a?.shelveSelection() }),
            Act(id: "index.refresh", title: "Оновити індекс дисків", menu: "Файл", run: { if let a { a.indexVolumes(a.sidebar.volumes, force: true) } }),
            Act.sep("Файл"),
            Act(id: "file.newFolder", title: "Нова тека", menu: "Файл", sc: ("n", [.command, .shift]), icon: "folder.badge.plus", run: { a?.active.newFolder() }),
            Act(id: "file.newFolderWith", title: "Нова тека з виділеним…", menu: "Файл", sc: ("n", [.command, .control]), run: { a?.active.newFolderWithSelection() }),
            Act(id: "file.open", title: "Відкрити", menu: "Файл", sc: (down, [.command]), run: { a?.active.openSelection() }),
            Act(id: "file.info", title: "Інформація", menu: "Файл", sc: ("i", [.command]), icon: "info.circle", run: { a?.active.showInfo() }),
            Act(id: "file.rename", title: "Перейменувати…", menu: "Файл", sc: ("r", [.command]), run: { a?.active.renameSelection() }),
            Act(id: "rename.batch", title: "Перейменувати пачкою…", menu: "Файл", sc: ("r", [.command, .shift]), feature: .rename, run: { if let p = a?.active { Rename.batch(p) } }),
            Act(id: "rename.windows", title: "Полікувати назви для Windows…", menu: "Файл", feature: .rename, run: { if let p = a?.active { Rename.windowsFix(p) } }),
            // T20: ⌘⇧C / ⌘⇧X — «копіювати / вирізати на той бік» (F5/F6 lack on a Mac keyboard; they still work).
            Act(id: "file.copyOther", title: "Копіювати в іншу панель", menu: "Файл", sc: ("c", [.command, .shift]), icon: "doc.on.doc", run: { a?.active.transferToOther(.copy) }),
            Act(id: "file.moveOther", title: "Перенести в іншу панель", menu: "Файл", sc: ("x", [.command, .shift]), run: { a?.active.transferToOther(.move) }),
            Act(id: "job.stop", title: "Зупинити копіювання", menu: "Файл", sc: (".", [.command]), run: { a?.cancelJobs() }),
            Act.sep("Файл"),
            Act(id: "file.trash", title: "У Кошик", menu: "Файл", sc: (del, [.command]), run: { a?.trashSelection() }),

            Act(id: "edit.undo", title: "Скасувати", menu: "Редагування", sc: ("z", [.command]), run: { a?.undo() }),
            Act.sep("Редагування"),
            Act(id: "edit.cut", title: "Вирізати", menu: "Редагування", sc: ("x", [.command]), run: { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }),
            Act(id: "edit.copy", title: "Копіювати", menu: "Редагування", sc: ("c", [.command]), run: { a?.copyCommand() }),
            Act(id: "edit.paste", title: "Вставити", menu: "Редагування", sc: ("v", [.command]), run: { a?.pasteCommand() }),
            Act(id: "edit.pasteMove", title: "Перемістити сюди", menu: "Редагування", sc: ("v", [.command, .option]), run: { a?.pasteCommand(move: true) }),
            Act(id: "edit.selectAll", title: "Виділити все", menu: "Редагування", sc: ("a", [.command]), run: {
                if let r = a?.window.firstResponder as? NSText { r.selectAll(nil) }
                else if let a, a.shelfShown, a.shelf.view.hasFocus(a.window.firstResponder) { a.shelf.view.selectAllItems() }
                else { a?.active.selectAll() }
            }),
            Act(id: "edit.copyPath", title: "Копіювати шлях", menu: "Редагування", sc: ("c", [.command, .option]), run: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(a?.active.selectedEntries().map(\.path).joined(separator: "\n") ?? "", forType: .string)
            }),

            Act(id: "view.list", title: "Список", menu: "Вигляд", sc: ("1", [.command]), run: { a?.setMode(.list) }),
            Act(id: "view.grid", title: "Плитка", menu: "Вигляд", sc: ("2", [.command]), run: { a?.setMode(.grid) }),
            Act(id: "view.media", title: "Медіа", menu: "Вигляд", sc: ("3", [.command]), feature: .media, run: { a?.setMode(.media) }),
            Act(id: "view.panes", title: "Одна / дві панелі", menu: "Вигляд", sc: ("2", [.command, .option]), icon: "rectangle.split.2x1", run: { a?.togglePanes() }),
            Act(id: "shelf.toggle", title: "Кошик збирання", menu: "Вигляд", sc: ("b", [.command, .shift]), feature: .shelf, icon: "tray", run: { a?.toggleShelf() }),
            Act(id: "view.hidden", title: "Показати приховані", menu: "Вигляд", sc: (".", [.command, .shift]), run: {
                guard let a else { return }
                for p in [a.left!, a.right!] { p.showHidden.toggle(); p.load(keepSelection: true) }
            }),

            Act(id: "nav.back", title: "Назад", menu: "Перехід", sc: ("[", [.command]), icon: "chevron.left", run: { a?.active.back() }),
            Act(id: "nav.forward", title: "Вперед", menu: "Перехід", sc: ("]", [.command]), icon: "chevron.right", run: { a?.active.forward() }),
            Act(id: "nav.up", title: "Вгору", menu: "Перехід", sc: (up, [.command]), run: { a?.active.up() }),
            Act(id: "nav.reload", title: "Оновити теку", menu: "Перехід", sc: ("r", [.command, .option]), icon: "arrow.clockwise", run: { a?.active.refreshFolder() }),
            Act(id: "nav.jump", title: "Перейти до теки…", menu: "Перехід", sc: ("p", [.command]), icon: "arrow.turn.down.right", run: { a?.showJump() }),
            Act(id: "palette.show", title: "Палітра дій…", menu: "Перехід", sc: ("k", [.command]), icon: "command", run: { a?.showPalette() }),
            Act.sep("Перехід"),
            Act(id: "changes.today", title: "Що змінилось сьогодні", menu: "Перехід", feature: .changes, icon: "clock.arrow.circlepath", run: { a?.showChanges("today") }),
            Act(id: "changes.yesterday", title: "Що змінилось вчора", menu: "", feature: .changes, run: { a?.showChanges("yesterday") }),
            Act(id: "changes.week", title: "Що змінилось цього тижня", menu: "Перехід", feature: .changes, run: { a?.showChanges("week") }),
            Act.sep("Перехід"),
            Act(id: "go.home", title: "Домівка", menu: "Перехід", sc: ("h", [.command, .shift]), icon: "house", run: { a?.active.go(home) }),
            Act(id: "go.downloads", title: "Завантаження", menu: "Перехід", sc: ("l", [.command, .option]), run: { a?.active.go(home.appendingPathComponent("Downloads")) }),
            Act(id: "go.desktop", title: "Робочий стіл", menu: "Перехід", sc: ("d", [.command, .shift]), run: { a?.active.go(home.appendingPathComponent("Desktop")) }),
            Act.sep("Перехід"),
            // ⌘K is the palette here, so Finder's «Connect to Server» sits on ⌥⌘K.
            Act(id: "server.connect", title: "Підключитися до сервера…", menu: "Перехід", sc: ("k", [.command, .option]), run: { a?.showServers() }),

            // Palette only.
            Act(id: "send.telegram", title: "Відправити в Telegram", menu: "", run: { if let p = a?.active { Send.telegram(p.selectedEntries().map(\.url)) } }),
            Act(id: "send.drive", title: "Відправити на Google Drive…", menu: "", run: { if let p = a?.active, !p.selectedEntries().isEmpty { DrivePicker.show(for: p.selectedEntries().map(\.url)) } }),
            Act(id: "send.driveLast", title: "Відправити на Drive в останню теку", menu: "", run: {
                Drive.load()
                guard let p = a?.active, let last = Drive.state.last, !p.selectedEntries().isEmpty else { a?.active.map { _ in NSSound.beep() }; return }
                Send.drive(p.selectedEntries().map(\.url), to: last)
            }),
            Act(id: "shelf.copy", title: "Скопіювати все з полиці сюди", menu: "", feature: .shelf, run: { a?.shelf.transfer(.copy) }),
            Act(id: "shelf.move", title: "Перенести все з полиці сюди", menu: "", feature: .shelf, run: { a?.shelf.transfer(.move) }),
            Act(id: "shelf.zip", title: "Стиснути полицю в zip", menu: "", feature: .shelf, run: { a?.shelf.zip() }),
            Act(id: "shelf.clear", title: "Очистити полицю", menu: "", feature: .shelf, run: { a?.shelf.clear() }),
        ]
    }

    /// Only the actions of switched-on features.
    static func visible(_ acts: [Act]) -> [Act] { acts.filter { Prefs.on($0.feature) } }

    /// For the ⌘K palette (T17): every visible action, plus «Вийняти X» for each plugged-in disk.
    static func palette(_ app: AppDelegate) -> [Act] {
        var out = visible(all(app)).filter { !$0.isSeparator }
        if Prefs.on(.eject) {
            out += app.diskActions().map { d in Act(id: d.id, title: d.title, menu: "", sc: ("e", [.command]), feature: .eject, run: d.run) }
        }
        return out
    }

    /// The main menu from the registry; separators never double up or hang at an end.
    static func buildMenu(_ acts: [Act]) -> NSMenu {
        let main = NSMenu()
        for name in menus {
            let top = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            let m = NSMenu(title: name)
            for act in visible(acts) where act.menu == name {
                if act.isSeparator {
                    if let last = m.items.last, !last.isSeparatorItem { m.addItem(.separator()) }
                    continue
                }
                let i = ClosureItem(title: act.title, key: act.key, action: act.run)
                i.keyEquivalentModifierMask = act.mods
                i.identifier = NSUserInterfaceItemIdentifier(act.id)
                m.addItem(i)
            }
            while m.items.last?.isSeparatorItem == true { m.removeItem(at: m.items.count - 1) }
            top.submenu = m
            main.addItem(top)
        }
        let win = NSMenuItem(title: "Вікно", action: nil, keyEquivalent: "")
        let wm = NSMenu(title: "Вікно")
        wm.addItem(withTitle: "Згорнути", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.submenu = wm
        main.addItem(win)
        NSApp?.windowsMenu = wm
        return main
    }

    /// Ids of every item in a menu tree (selftest).
    static func ids(_ m: NSMenu) -> Set<String> {
        var out = Set<String>()
        for i in m.items {
            if let id = i.identifier?.rawValue { out.insert(id) }
            if let s = i.submenu { out.formUnion(ids(s)) }
        }
        return out
    }
}

// MARK: toolbar

/// The window toolbar as a real `NSToolbar`: «Налаштувати панель…» drags buttons in and out; the order is saved in
/// the settings file (not in UserDefaults), and switched-off features' buttons are left out.
final class ToolbarController: NSObject, NSToolbarDelegate {
    weak var app: AppDelegate?
    let toolbar = NSToolbar(identifier: "RustliftMain")
    private var applying = false
    private var acts: [String: Act] = [:]

    init(app: AppDelegate) {
        self.app = app
        super.init()
        toolbar.delegate = self
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: NSToolbar.willAddItemNotification, object: toolbar)
        NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: NSToolbar.didRemoveItemNotification, object: toolbar)
    }

    static func ident(_ id: String) -> NSToolbarItem.Identifier {
        switch id {
        case "space.fixed": return .space
        case "space.flexible": return .flexibleSpace
        default: return NSToolbarItem.Identifier(id)
        }
    }
    static func id(_ i: NSToolbarItem.Identifier) -> String {
        switch i {
        case .space: return "space.fixed"
        case .flexibleSpace: return "space.flexible"
        default: return i.rawValue
        }
    }

    private func allowedIDs() -> [String] {
        ["back", "forward", "viewmode", "jump", "shelf", "search", "newfolder", "home", "space", "dupes", "changes", "eject", "panes", "settings", "space.fixed", "space.flexible"]
            .filter { Prefs.on(Actions.toolbarFeature($0)) }
    }

    /// Puts the saved buttons on the toolbar.
    func apply() {
        acts = Dictionary(Actions.all(app).filter { !$0.isSeparator }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        applying = true
        while !toolbar.items.isEmpty { toolbar.removeItem(at: 0) }
        let allowed = Set(allowedIDs())
        for (n, id) in Prefs.s.toolbar.filter({ allowed.contains($0) }).enumerated() {
            toolbar.insertItem(withItemIdentifier: Self.ident(id), at: n)
        }
        applying = false
    }

    @objc private func changed(_ n: Notification) {
        guard !applying else { return }
        // The toolbar finishes its change after the notification: read it on the next turn of the run loop.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let now = self.toolbar.items.map { Self.id($0.itemIdentifier) }
            // Buttons of switched-off features stay saved, so turning the feature on brings them back.
            let hidden = Prefs.s.toolbar.filter { !Prefs.on(Actions.toolbarFeature($0)) }
            Prefs.update("toolbar") { $0.toolbar = now + hidden }
        }
    }

    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { allowedIDs().map(Self.ident) }
    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        Prefs.defaults.toolbar.filter { Prefs.on(Actions.toolbarFeature($0)) }.map(Self.ident)
    }

    func toolbar(_ t: NSToolbar, itemForItemIdentifier ident: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let id = ident.rawValue
        let item = NSToolbarItem(itemIdentifier: ident)
        guard let app else { return item }
        switch id {
        case "search":
            item.label = "Пошук"
            item.paletteLabel = Actions.toolbarNames[id] ?? id
            item.view = flag ? app.search.box : SearchPlaceholder()
            return item
        case "viewmode":
            item.label = "Вид"
            item.paletteLabel = Actions.toolbarNames[id] ?? id
            item.view = flag ? app.viewSegView : symbolView("list.bullet")
            return item
        default:
            guard let actID = Actions.toolbarAct[id], let act = acts[actID] ?? Actions.all(app).first(where: { $0.id == actID }) else { return nil }
            item.label = act.title.replacingOccurrences(of: "…", with: "")
            item.paletteLabel = item.label
            item.toolTip = act.keyLabel.isEmpty ? act.title : "\(act.title) (\(act.keyLabel))"
            let b = app.toolButton(act.icon ?? "circle", item.toolTip ?? act.title, act.run)
            b.setAccessibilityLabel(act.title)
            item.view = b
            return item
        }
    }

    private func symbolView(_ name: String) -> NSView {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 28, height: 26))
        let i = symbol(name, 13, T.muted)
        v.addSubview(i)
        NSLayoutConstraint.activate([i.centerXAnchor.constraint(equalTo: v.centerXAnchor), i.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                                     v.widthAnchor.constraint(equalToConstant: 28), v.heightAnchor.constraint(equalToConstant: 26)])
        return v
    }
}

/// What the customization palette shows for the search box (the real one lives on the toolbar).
final class SearchPlaceholder: NSView {
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 160, height: 26))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = T.field.cgColor
        let l = label("Пошук і помічник", T.ui(11.5), T.muted)
        addSubview(l)
        NSLayoutConstraint.activate([l.centerXAnchor.constraint(equalTo: centerXAnchor), l.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     widthAnchor.constraint(equalToConstant: 160), heightAnchor.constraint(equalToConstant: 26)])
    }
    required init?(coder: NSCoder) { fatalError() }
}

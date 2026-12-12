// Package 11 «Шліфування»: checks across all night packages that no single package owns — keys taken twice,
// the right-click menu staying short, the T6 dialogs without clicks, VoiceOver names and the keyboard in
// secondary windows. Run by `--selftest`.
import AppKit

func polishSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default

    // 1. Every shortcut in the action registry (menu, toolbar, palette) belongs to one action only.
    let acts = Actions.all(nil).filter { !$0.isSeparator && !$0.key.isEmpty }
    var seen: [String: String] = [:]
    var twice: [String] = []
    for a in acts {
        let k = "\(a.mods.intersection(.deviceIndependentFlagsMask).rawValue)|\(a.key.lowercased())"
        if let other = seen[k] { twice.append("\(a.keyLabel): \(other) і \(a.id)") } else { seen[k] = a.id }
    }
    check("клавіші: жодне сполучення не зайняте двічі", twice.isEmpty && acts.count > 30,
          twice.isEmpty ? "\(acts.count) сполучень, усі різні" : twice.joined(separator: "; "))

    // 2. The right-click menu on the busiest selection (an archive + a picture + a folder) stays short.
    let dir = base.appendingPathComponent("Полиця меню")
    try? fm.createDirectory(at: dir.appendingPathComponent("Тека"), withIntermediateDirectories: true)
    fm.createFile(atPath: dir.appendingPathComponent("а.zip").path, contents: Data([0x50, 0x4b, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)))
    fm.createFile(atPath: dir.appendingPathComponent("б.png").path, contents: Data("x".utf8))
    let pane = Pane(start: dir)
    pane.load()
    pane.select(paths: [dir.appendingPathComponent("а.zip").path])
    let one = pane.contextMenu().items.filter { !$0.isSeparatorItem }
    pane.selectAll()
    let all = pane.contextMenu().items.filter { !$0.isSeparatorItem }
    let longest = max(one.count, all.count)
    // T20: «Стиснути» is one line without a format to choose (zip); 7z only in the palette.
    let packed = all.contains { $0.title == "Стиснути в zip" && $0.submenu == nil } && !all.contains { $0.title.contains("7z") }
    check("правий клік: меню коротке (не більше 16 рядків), «Стиснути в zip» — один пункт без вибору формату", longest <= 16 && packed,
          "на архіві \(one.count), на трьох різних \(all.count): " + one.map(\.title).joined(separator: " · "))

    // 3. T6 dialogs without clicks: favourites add / rename / order / remove, saving a search, renaming and
    //    changing a smart folder — on a throwaway registry; folders on disk never change.
    let lib = LibraryController()
    let file = base.appendingPathComponent("projects-polish.json").path
    try? "{}".write(toFile: file, atomically: true, encoding: .utf8)
    lib.loadSync(file: file)
    var prompts: [String] = []
    var reply: String? = nil
    lib.answer = { title, _ in prompts.append(title); return reply }
    let a = base.appendingPathComponent("Улюблена А").path, b = base.appendingPathComponent("Улюблена Б").path
    for p in [a, b] { try? fm.createDirectory(atPath: p, withIntermediateDirectories: true) }
    let added = lib.add(folders: [a, b, a], to: "favorites")
    func fire(_ m: NSMenu, _ title: String) { if let i = m.items.firstIndex(where: { $0.title.hasPrefix(title) }) { m.performActionForItem(at: i) } }
    reply = "Моя тека"
    fire(lib.menu(for: lib.favorites[0]), "Перейменувати")
    reply = nil
    fire(lib.menu(for: lib.favorites[1]), "Перейменувати")        // «Скасувати»: the name stays
    fire(lib.menu(for: lib.favorites[1]), "Вище")
    let order = lib.favorites.map { LibraryController.displayName($0) }
    fire(lib.menu(for: lib.favorites[0]), "Прибрати")
    let favOK = added == 2 && order == ["Улюблена Б", "Моя тека"] && lib.favorites.map(\.path) == [a] && fm.fileExists(atPath: b)
    reply = "Свіжі PDF"
    lib.saveSearch("pdf за тиждень", plan: nil)
    reply = "   "
    lib.saveSearch("порожня назва", plan: nil)                      // only spaces = cancelled
    reply = "PDF тижня"
    fire(lib.smartMenu(for: lib.reg.smart.last!), "Перейменувати")
    reply = "pdf за місяць"
    fire(lib.smartMenu(for: lib.reg.smart.last!), "Змінити запит")
    let smart = lib.reg.smart.last
    let back = (try? Core.projectsLoad(file: file, root: "/nonexistent-rustlift"))?.registry
    let smartOK = lib.reg.smart.filter { $0.query.hasPrefix("pdf") }.count == 1 && smart?.name == "PDF тижня" && smart?.query == "pdf за місяць"
        && back?.smart.last?.name == "PDF тижня" && back?.favorites?.map(\.path) == [a]
    check("діалоги T6 без кліків: улюблені (додати, перейменувати, скасувати, вище, прибрати), розумна тека (зберегти, порожня назва, перейменувати, змінити запит)",
          favOK && smartOK && prompts.count == 6,
          "порядок \(order), розумна «\(smart?.name ?? "—")» → «\(smart?.query ?? "—")», запитів \(prompts.count)")

    // 4. VoiceOver: every clickable thing in the sidebar is a button with a name; ⏏ says which disk.
    let side = Sidebar()
    side.frame = NSRect(x: 0, y: 0, width: 236, height: 2000)
    func hits(_ v: NSView) -> [Hit] { ((v as? Hit).map { [$0] } ?? []) + v.subviews.flatMap(hits) }
    let clickable = hits(side).filter { $0.onClick != nil }
    let unnamed = clickable.filter { ($0.accessibilityLabel() ?? "").isEmpty || $0.accessibilityRole() != .button }
    let ejects = clickable.filter { $0.accessibilityLabel()?.hasPrefix("Вийняти «") == true }
    let removable = side.volumes.filter { $0.online && $0.removable && $0.path != "/" }.count
    check("доступність: кожна кнопка бічного меню — «кнопка» з назвою для VoiceOver, ⏏ називає диск",
          !clickable.isEmpty && unnamed.isEmpty && ejects.count == removable,
          "кнопок \(clickable.count), без назви \(unnamed.count), ⏏ \(ejects.count) з \(removable)")
    let hit = Hit()
    hit.onClick = {}
    hit.toolTip = "Додати поточну теку (⌃⌘T). Тека на диску не змінюється"
    var pressed = false
    hit.onClick = { pressed = true }
    _ = hit.accessibilityPerformPress()
    check("доступність: кнопка-значок натискається VoiceOver і має коротку назву з підказки", pressed && hit.accessibilityLabel() == "Додати поточну теку (⌃⌘T)",
          hit.accessibilityLabel() ?? "—")

    // 5. Secondary windows: Esc closes them and the keyboard lands in the first list.
    let w = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    let table = NSTableView()
    let scroll = NSScrollView(frame: w.contentView!.bounds); scroll.documentView = table
    w.contentView?.addSubview(scroll)
    let first = ToolWindow.firstList(in: w.contentView!)
    w.orderFront(nil)
    let wasVisible = w.isVisible
    w.cancelOperation(nil)
    check("клавіатура: другорядні вікна закриваються Esc, фокус стає в перший список", first === table && wasVisible && !w.isVisible,
          "список \(first === table ? "знайдено" : "ні"), Esc \(w.isVisible ? "не закрив" : "закрив")")
}

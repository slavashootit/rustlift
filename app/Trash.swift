// T19 «Смітник»: in the sidebar (empty / how many), opens as a folder; right click inside: «Повернути назад»,
// «Видалити назавжди…», «Очистити Смітник…» (both ask first). External disks keep their own `.Trashes/<uid>`.
// «Повернути» knows where a file came from when Rustlift threw it away (trash-log.json); for files thrown away by
// Finder it shows them in Finder, where «Повернути» is one click.
import AppKit

enum Trash {
    /// Tests point this at throwaway folders; nil = the real trashes.
    static var roots: [URL]?
    static var logFile = Core.support.appendingPathComponent("trash-log.json")
    /// Tests answer the «are you sure» questions; nil = a real alert.
    static var confirm: ((String, String) -> Bool)?

    static var home: URL { roots?.first ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash") }

    /// Every trash folder: the home one and each mounted disk's `.Trashes/<uid>`.
    static func all() -> [(name: String, url: URL)] {
        if let roots { return roots.enumerated().map { ($0.offset == 0 ? "Смітник" : "Смітник на \($0.element.lastPathComponent)", $0.element) } }
        // Main thread: what the last background look found (asking the disks here froze the window — 2026-12-07).
        if Thread.isMainThread {
            if allCache == nil { refresh() }
            return allCache ?? [("Смітник", home)]
        }
        return scanAll()
    }

    private static func scanAll() -> [(name: String, url: URL)] {
        var out = [("Смітник", home)]
        let uid = getuid()
        for v in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? [] where v.path != "/" {
            let t = v.appendingPathComponent(".Trashes/\(uid)")
            if FileManager.default.fileExists(atPath: t.path) {
                let name = (try? v.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? v.lastPathComponent
                out.append(("Смітник на \(name)", t))
            }
        }
        return out
    }

    /// One «Смітник» (the user, 2026-12-08): the home trash folder also shows what lies in the disks' trashes.
    static func merged(into url: URL) -> [String] {
        guard url.standardizedFileURL.path == home.standardizedFileURL.path else { return [] }
        return all().dropFirst().map(\.url.path)
    }

    /// The one number in the sidebar: everything in every trash.
    static func totalBadge() -> String {
        let each = all().map { cachedBadge($0.url) }
        guard let first = each.first, first != "?", first != "…" else { return each.first ?? "…" }
        if each.contains("999+") { return "999+" }
        let n = each.reduce(0) { $0 + (Int($1) ?? 0) }
        return n == 0 ? "порожній" : n >= 1000 ? "999+" : "\(n)"
    }

    static func isTrash(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path
        return all().contains { p == $0.url.standardizedFileURL.path }
    }

    /// Top-level items of one trash; nil when macOS does not let us read it (no Full Disk Access).
    static func items(_ root: URL) -> [URL]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        return names.filter { $0 != ".DS_Store" && $0 != ".localized" }.map { root.appendingPathComponent($0) }
    }

    // MARK: sidebar cache (filled off the main thread)

    private static var allCache: [(name: String, url: URL)]?
    private static var badgeCache: [String: String] = [:]
    private static var lastLook = Date.distantPast
    private static var looking = false
    private static var again = false
    private static let queue = DispatchQueue(label: "rustlift.trash", qos: .utility)
    /// Called on the main thread when a fresh look changed what the sidebar shows.
    static var onChange: (() -> Void)?

    /// Badge for the sidebar without touching the disk: the last known one.
    static func cachedBadge(_ root: URL) -> String {
        if roots != nil { return badge(root) }
        // Read once (start, a disk in or out, Rustlift's own trash actions) — not on every click (the user, 2026-12-07).
        if allCache == nil { refresh() }
        return badgeCache[root.path] ?? "…"
    }

    /// Looks at every trash in the background; the sidebar redraws only if something changed.
    static func refresh() {
        guard roots == nil else { return }
        if looking { again = true; return }
        looking = true
        queue.async {
            let found = scanAll()
            var badges: [String: String] = [:]
            for t in found { badges[t.url.path] = badge(t.url) }
            DispatchQueue.main.async {
                looking = false
                lastLook = Date()
                let changed = badges != badgeCache || allCache?.map(\.url) != found.map(\.url)
                allCache = found
                badgeCache = badges
                if changed { onChange?() }
                if again { again = false; refresh() }
            }
        }
    }

    /// «порожній», «12», or «?» (not readable) — for the sidebar.
    static func badge(_ root: URL) -> String {
        guard let d = opendir(root.path) else { return "?" }
        defer { closedir(d) }
        var n = 0
        while let e = readdir(d), n < 1000 {
            let name = withUnsafePointer(to: e.pointee.d_name) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            if name == "." || name == ".." || name == ".DS_Store" || name == ".localized" || name.hasPrefix("._") { continue }
            n += 1
        }
        return n == 0 ? "порожній" : n >= 1000 ? "999+" : "\(n)"
    }

    // MARK: where things came from

    struct Record: Codable { var original: String; var trashed: String }

    static func readLog() -> [Record] {
        guard let d = try? Data(contentsOf: logFile) else { return [] }
        return (try? JSONDecoder().decode([Record].self, from: d)) ?? []
    }
    static func writeLog(_ r: [Record]) {
        try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Only what is still in a trash; the last 2000.
        let alive = r.filter { FileManager.default.fileExists(atPath: $0.trashed) }.suffix(2000)
        try? JSONEncoder().encode(Array(alive)).write(to: logFile, options: .atomic)
    }
    static func remember(_ pairs: [(String, URL)]) {
        writeLog(readLog() + pairs.map { Record(original: $0.0, trashed: $0.1.path) })
    }

    /// Puts items back where Rustlift took them from. Returns (restored paths, items Rustlift does not know).
    @discardableResult
    static func putBack(_ urls: [URL]) -> (restored: [String], unknown: [URL]) {
        var log = readLog()
        let fm = FileManager.default
        var restored: [String] = [], unknown: [URL] = []
        for u in urls {
            guard let i = log.lastIndex(where: { $0.trashed == u.path }) else { unknown.append(u); continue }
            var dest = URL(fileURLWithPath: log[i].original)
            try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) {
                let ext = dest.pathExtension, stem = dest.deletingPathExtension().lastPathComponent
                dest = dest.deletingLastPathComponent().appendingPathComponent(stem + " (повернуто)" + (ext.isEmpty ? "" : ".\(ext)"))
            }
            do {
                try fm.moveItem(at: u, to: dest)
                restored.append(dest.path)
                log.remove(at: i)
            } catch { unknown.append(u) }
        }
        writeLog(log)
        return (restored, unknown)
    }

    // MARK: for good

    /// T29: asked with a hold-to-confirm button (hold it down to the end); «Скасувати» (Esc) stays as the way out.
    static func ask(_ title: String, _ text: String, hold: String = "Видалити назавжди") -> Bool {
        if let confirm { return confirm(title, text) }
        return HoldConfirm.ask(title: title, text: text, hold: hold)
    }

    static func describe(_ urls: [URL]) -> String {
        urls.count == 1 ? "«\(urls[0].lastPathComponent)»" : "\(urls.count) об'єктів"
    }

    /// Deletes items for good after asking. Returns how many went.
    @discardableResult
    static func deleteForever(_ urls: [URL]) -> Int {
        guard !urls.isEmpty, ask("Видалити назавжди \(describe(urls))?", "Це не можна скасувати: ні ⌘Z, ні Смітника вже не буде.") else { return 0 }
        var n = 0
        for u in urls where (try? FileManager.default.removeItem(at: u)) != nil { n += 1 }
        writeLog(readLog())
        return n
    }

    /// Empties every trash (home + plugged-in disks) after asking. Returns (deleted, not readable trashes).
    @discardableResult
    static func empty() -> (deleted: Int, blocked: [String]) {
        var all: [URL] = [], blocked: [String] = []
        for t in self.all() { if let i = items(t.url) { all += i } else { blocked.append(t.name) } }
        guard !all.isEmpty else { return (0, blocked) }
        let where_ = self.all().count > 1 ? " (і на зовнішніх дисках)" : ""
        guard ask("Очистити Смітник\(where_)?", "\(all.count) об'єктів буде видалено назавжди. Це не можна скасувати.", hold: "Очистити Смітник") else { return (0, blocked) }
        var n = 0
        for u in all where (try? FileManager.default.removeItem(at: u)) != nil { n += 1 }
        writeLog([])
        return (n, blocked)
    }

    static let noAccess = "macOS не дає Rustlift читати Смітник. Натисни кнопку нижче, увімкни Rustlift у «Повному доступі до диска» й перезапусти його."

    /// The alert version: the same text and a button straight to Full Disk Access.
    static func askAccess() {
        let a = NSAlert()
        a.messageText = "Немає доступу до Смітника"
        a.informativeText = "macOS не дає Rustlift читати Смітник. Увімкни Rustlift у «Повному доступі до диска», потім перезапусти Rustlift."
        a.addButton(withTitle: "Відкрити налаштування доступу")
        a.addButton(withTitle: "Пізніше")
        if a.runModal() == .alertFirstButtonReturn { (NSApp.delegate as? AppDelegate)?.active?.openAccessSettings() }
    }

    /// Right click inside a trash folder.
    static func menuItems(for urls: [URL], in pane: Pane) -> [NSMenuItem] {
        let app = NSApp.delegate as? AppDelegate
        var out: [NSMenuItem] = []
        func add(_ t: String, _ icon: String, _ a: @escaping () -> Void) {
            let i = ClosureItem(title: t, key: "", action: a)
            i.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            out.append(i)
        }
        if !urls.isEmpty {
            add("Повернути назад", "arrow.uturn.backward") { [weak pane] in
                let r = putBack(urls)
                pane?.load()
                app?.sidebar.refresh()
                if !r.unknown.isEmpty {
                    DefaultViewer.revealInFinder(r.unknown)
                    app?.note("\(r.restored.count) повернуто. Ще \(r.unknown.count) викинув не Rustlift — у Finder: правий клік → «Повернути»")
                } else {
                    app?.note("Повернуто: \(r.restored.count)")
                }
            }
            add("Показати у Finder", "folder") { DefaultViewer.revealInFinder(urls) }
            out.append(.separator())
            add("Видалити назавжди…", "trash.slash") { [weak pane] in
                let n = deleteForever(urls)
                pane?.load(); app?.sidebar.refresh()
                if n > 0 { app?.note("Видалено назавжди: \(n)") }
            }
        }
        add("Очистити Смітник…", "trash") { [weak pane] in
            let r = empty()
            pane?.load(); app?.sidebar.refresh()
            if r.deleted > 0 { app?.note("Смітник очищено: \(r.deleted)") }
            if !r.blocked.isEmpty { askAccess() }
        }
        return out
    }
}

// MARK: - selftest

func trashSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T19-trash")
    let home = dir.appendingPathComponent("Trash"), disk = dir.appendingPathComponent("KINGSTON/.Trashes/501")
    let work = dir.appendingPathComponent("Робота")
    for d in [home, disk, work] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
    Trash.roots = [home, disk]
    Trash.logFile = dir.appendingPathComponent("trash-log.json")
    defer { Trash.roots = nil; Trash.logFile = Core.support.appendingPathComponent("trash-log.json"); Trash.confirm = nil }
    let emptyBadge = Trash.badge(home)
    // Thrown away by Rustlift → we know where from.
    let orig = work.appendingPathComponent("кошторис.pdf")
    fm.createFile(atPath: orig.path, contents: Data("x".utf8))
    let inTrash = home.appendingPathComponent("кошторис.pdf")
    try? fm.moveItem(at: orig, to: inTrash)
    Trash.remember([(orig.path, inTrash)])
    let foreign = home.appendingPathComponent("чуже.txt")
    fm.createFile(atPath: foreign.path, contents: Data("x".utf8))
    fm.createFile(atPath: disk.appendingPathComponent("кліп.mov").path, contents: Data("x".utf8))
    let badge = Trash.badge(home)
    let one = Pane(start: home)
    one.load()
    let together = Set(one.entries.map(\.name))
    check("смітник один: у ньому файли Мака й дисків, число спільне",
          together == ["кошторис.pdf", "чуже.txt", "кліп.mov"] && Trash.totalBadge() == "3",
          "\(together.sorted().joined(separator: ", ")) · \(Trash.totalBadge())")
    let r = Trash.putBack([inTrash, foreign])
    let back = r.restored == [orig.path] && fm.fileExists(atPath: orig.path) && r.unknown == [foreign]
    // Asked and said no → nothing goes; said yes → gone.
    var asked: [String] = []
    Trash.confirm = { t, _ in asked.append(t); return false }
    let kept = Trash.deleteForever([foreign]) == 0 && fm.fileExists(atPath: foreign.path)
    Trash.confirm = { t, _ in asked.append(t); return true }
    let gone = Trash.deleteForever([foreign]) == 1 && !fm.fileExists(atPath: foreign.path)
    fm.createFile(atPath: home.appendingPathComponent("ще.txt").path, contents: Data("x".utf8))
    let e = Trash.empty()
    let emptied = e.deleted == 2 && Trash.items(home)?.isEmpty == true && Trash.items(disk)?.isEmpty == true && fm.fileExists(atPath: orig.path)
    let pane = Pane(start: home)
    pane.load()
    let menu = Trash.menuItems(for: [], in: pane).map(\.title)
    check("смітник: порожній/скільки, «Повернути назад» туди, звідки викинув Rustlift, чуже — у Finder, видалення й очищення лише після «так», зовнішні .Trashes теж",
          emptyBadge == "порожній" && badge == "2" && back && kept && gone && emptied && asked.count == 3 && Trash.isTrash(disk) && menu == ["Очистити Смітник…"],
          "значок \(emptyBadge) → \(badge), повернуто \(back), «ні» \(kept), «так» \(gone), очищено \(e.deleted), питань \(asked.count)")
}

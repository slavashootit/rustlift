// Sidebar library: «Улюблені» (the user's own folders, first taken from ForkLift) and smart folders (saved searches).
// The registry file still carries auto-discovered projects for later use, but the sidebar no longer shows them.
import AppKit
import SQLite3

struct Project: Codable, Equatable {
    var id: String
    var name: String
    var folders: [String]
    var left: [String] = []
    var right: [String] = []
    var pinned = false
    var notes: [String] = []
}

struct Fav: Codable, Equatable {
    var name: String = ""
    var path: String
}

struct SmartFolder: Codable, Equatable {
    var id: String
    var name: String
    var query: String
    var plan: Plan?
}

extension Plan: Equatable {
    static func == (a: Plan, b: Plan) -> Bool {
        (try? JSONEncoder().encode(a)) == (try? JSONEncoder().encode(b))
    }
}

struct ProjectRegistry: Codable {
    var favorites: [Fav]?
    var projects: [Project] = []
    var smart: [SmartFolder] = []
    var dismissed: [String] = []
}

struct LoadedProjects: Decodable {
    let registry: ProjectRegistry
    let activity: [String: Int64]
    let added: Int
}

extension Core {
    static let projectsFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Rustlift/projects.json").path
    static let projectsRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Claude/Projects").path

    static func projectsLoad(file: String = projectsFile, root: String = projectsRoot, rediscover: Bool = false) throws -> LoadedProjects {
        try callPublic(rl_projects_open(file, root, rediscover), LoadedProjects.self)
    }

    static func projectsSave(_ r: ProjectRegistry, file: String = projectsFile) throws -> LoadedProjects {
        let json = String(data: try JSONEncoder().encode(r), encoding: .utf8)!
        return try callPublic(rl_projects_save(file, json), LoadedProjects.self)
    }
}

// MARK: ForkLift favourites

enum ForkLift {
    static let db = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Group Containers/J3CP9BBBN6.com.binarynights.ForkLift/Favorites.sqlite")

    /// Local favourites shown in ForkLift's sidebar, in its order. Reads a copy, never ForkLift's own file.
    static func favourites(from file: URL = db) -> [Fav] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return [] }
        let tmp = fm.temporaryDirectory.appendingPathComponent("rustlift-forklift-\(getpid())")
        try? fm.removeItem(at: tmp)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        for ext in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: file.path + ext)
            if fm.fileExists(atPath: src.path) { try? fm.copyItem(at: src, to: tmp.appendingPathComponent("f.sqlite" + ext)) }
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(tmp.appendingPathComponent("f.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT ZDATA FROM ZFAVORITE", -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var rows: [(Double, Fav)] = []
        let home = fm.homeDirectoryForCurrentUser.path
        while sqlite3_step(st) == SQLITE_ROW {
            guard let blob = sqlite3_column_blob(st, 0) else { continue }
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(st, 0)))
            guard let d = (try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSDictionary.self, NSString.self, NSNumber.self, NSDate.self, NSArray.self], from: data)) as? [String: Any],
                  d["type"] as? String == "local", (d["hideFromSidebar"] as? Bool) != true,
                  var path = d["path"] as? String else { continue }
            if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + path.dropFirst(1) }
            if path.count > 1, path.hasSuffix("/") { path.removeLast() }
            rows.append(((d["sortIndex"] as? NSNumber)?.doubleValue ?? 999, Fav(name: d["name"] as? String ?? "", path: path)))
        }
        return rows.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// ForkLift is installed but its data could not be read (macOS guards other apps' data from Rustlift).
    static var blocked: Bool { FileManager.default.fileExists(atPath: db.deletingLastPathComponent().path) && favourites().isEmpty }

    /// Puts ForkLift's favourites into the registry: replaces the starter set, otherwise adds only new folders.
    /// Returns how many were added, or nil when ForkLift's list could not be read.
    @discardableResult
    static func importInto(file: String = Core.projectsFile) -> Int? {
        let fl = favourites()
        guard !fl.isEmpty, var r = (try? Core.projectsLoad(file: file))?.registry else { return nil }
        var list = r.favorites ?? []
        if list.isEmpty || list == fallback { list = [] }
        let new = fl.filter { f in !list.contains { $0.path == f.path } }
        r.favorites = list + new
        _ = try? Core.projectsSave(r, file: file)
        return new.count
    }

    static var fallback: [Fav] {
        let h = FileManager.default.homeDirectoryForCurrentUser.path
        return [h, h + "/Desktop", h + "/Downloads", h + "/Documents"].map { Fav(path: $0) }
    }
}

/// Keeps the registry and answers the sidebar's menus.
final class LibraryController {
    weak var app: AppDelegate?
    private(set) var reg = ProjectRegistry()
    private(set) var counts: [String: Int] = [:]
    private let queue = DispatchQueue(label: "rustlift.library", qos: .utility)
    var onChange: (() -> Void)?

    var favorites: [Fav] { reg.favorites ?? [] }

    func load() {
        queue.async { [weak self] in
            guard var r = (try? Core.projectsLoad())?.registry else { return }
            if r.favorites == nil {
                // First run of «Улюблені»: take ForkLift's list; the auto-found projects are dropped (the user, 2026-12-04).
                // When macOS keeps ForkLift's data from Rustlift, show the starter set but don't save it,
                // so a later run (with access) still takes ForkLift's list.
                let fl = ForkLift.favourites()
                r.projects = []
                if fl.isEmpty {
                    r.favorites = ForkLift.fallback
                } else {
                    r.favorites = fl
                    _ = try? Core.projectsSave(r)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.reg = r
                self.onChange?()
                self.refreshCounts()
            }
        }
    }

    /// The registry file (selftest points it at a throwaway copy).
    var file = Core.projectsFile

    /// Reads the registry now (selftest).
    func loadSync(file f: String) {
        file = f
        if let r = try? Core.projectsLoad(file: f, root: "/nonexistent-rustlift").registry { reg = r }
    }

    private func save() {
        _ = try? Core.projectsSave(reg, file: file)
        onChange?()
    }

    // MARK: favourites

    static func displayName(_ f: Fav) -> String {
        if !f.name.isEmpty { return f.name }
        if f.path == "/Applications" { return "Програми" }
        if f.path == FileManager.default.homeDirectoryForCurrentUser.path { return "Домівка" }
        if Servers.isRemote(f.path) { return (f.path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping }   // a server is not asked
        return FileManager.default.displayName(atPath: f.path).precomposedStringWithCanonicalMapping
    }

    static func icon(_ f: Fav) -> String {
        let h = FileManager.default.homeDirectoryForCurrentUser.path
        switch f.path {
        case h: return "house"
        case h + "/Desktop": return "menubar.dock.rectangle"
        case h + "/Downloads": return "arrow.down.circle"
        case h + "/Documents": return "doc"
        case h + "/Pictures": return "photo"
        case h + "/Movies": return "film"
        case "/Applications": return "app.badge"
        default: return "folder"
        }
    }

    func addCurrentFolder() {
        guard let app else { return }
        let path = app.active.tab.url.path
        var list = favorites
        guard !list.contains(where: { $0.path == path }) else { app.noteStatus("«\(app.active.tab.url.lastPathComponent)» уже в улюблених"); return }
        list.append(Fav(path: path))
        reg.favorites = list
        save()
        app.noteStatus("Додано в улюблені: «\(app.active.tab.url.lastPathComponent)»")
    }

    func open(_ f: Fav) {
        guard let app else { return }
        if Servers.isRemote(f.path) || FileManager.default.fileExists(atPath: f.path) {
            app.active.go(URL(fileURLWithPath: f.path, isDirectory: true))
            app.active.focusContent()
        } else if let server = Servers.bridgeTarget(for: f.path) {
            // A folder on an FTP/SFTP server that is not connected now: connect, then open it.
            app.connectSaved(server.address, inner: server.inner)
        } else if f.path.hasPrefix("/Volumes/") {
            let disk = f.path.split(separator: "/").dropFirst().first.map(String.init) ?? "Диск"
            app.noteStatus("\(disk) у шухляді — підключи диск")
        } else {
            app.noteStatus("Теки «\(Self.displayName(f))» вже нема")
        }
    }

    func menu(for f: Fav) -> NSMenu {
        let m = NSMenu()
        let i = favorites.firstIndex(of: f) ?? 0
        if FileManager.default.fileExists(atPath: f.path) {
            m.addItem(ClosureItem(title: "Відкрити в новій вкладці", key: "") { [weak self] in
                self?.app?.active.showInNewTab(URL(fileURLWithPath: f.path))
            })
            m.addItem(.separator())
        }
        m.addItem(ClosureItem(title: "Перейменувати…", key: "") { [weak self] in
            guard let self, let n = self.ask("Перейменувати в улюблених", "Назва в боковому меню (тека на диску не змінюється):", Self.displayName(f)) else { return }
            var l = self.favorites
            if let j = l.firstIndex(of: f) { l[j].name = n; self.reg.favorites = l; self.save() }
        })
        if i > 0 { m.addItem(ClosureItem(title: "Вище", key: "") { [weak self] in self?.move(f, by: -1) }) }
        if i < favorites.count - 1 { m.addItem(ClosureItem(title: "Нижче", key: "") { [weak self] in self?.move(f, by: 1) }) }
        m.addItem(.separator())
        m.addItem(ClosureItem(title: "Прибрати з улюблених — з меню, тека на диску лишається", key: "") { [weak self] in
            guard let self else { return }
            self.reg.favorites = self.favorites.filter { $0 != f }
            self.save()
        })
        m.addItem(.separator())
        let p = NSMenuItem(title: f.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"), action: nil, keyEquivalent: "")
        p.isEnabled = false
        m.addItem(p)
        return m
    }

    private func move(_ f: Fav, by d: Int) {
        var l = favorites
        guard let i = l.firstIndex(of: f), l.indices.contains(i + d) else { return }
        l.swapAt(i, i + d)
        reg.favorites = l
        save()
    }

    // MARK: sidebar editing (T15) — only the menu changes, never the disk

    /// Moves an item inside a sidebar list ("favorites", "smart", "projects") to a new index.
    func reorder(_ list: String, from i: Int, to j: Int) {
        func mv<E>(_ a: inout [E]) {
            guard a.indices.contains(i) else { return }
            let x = a.remove(at: i)
            a.insert(x, at: min(max(j > i ? j - 1 : j, 0), a.count))
        }
        switch list {
        case "favorites": var l = favorites; mv(&l); reg.favorites = l
        case "smart": mv(&reg.smart)
        case "projects": mv(&reg.projects)
        default: return
        }
        save()
    }

    /// Folders dropped on «Улюблені» (or «Проєкти»): added at `index`, repeats skipped. Returns how many were new.
    @discardableResult
    func add(folders: [String], to list: String, at index: Int? = nil) -> Int {
        var n = 0
        switch list {
        case "projects":
            for p in folders where !reg.projects.contains(where: { $0.folders.contains(p) }) {
                let name = (p as NSString).lastPathComponent
                reg.projects.insert(Project(id: "p\(Int(Date().timeIntervalSince1970 * 1000))\(n)", name: name, folders: [p]), at: min(index ?? reg.projects.count, reg.projects.count))
                n += 1
            }
        default:
            var l = favorites
            for p in folders where !l.contains(where: { $0.path == p }) {
                l.insert(Fav(path: p), at: min((index ?? l.count) + n, l.count))
                n += 1
            }
            reg.favorites = l
        }
        if n > 0 { save() }
        return n
    }

    /// «Прибрати з меню»: the entry goes, the folder on disk stays.
    func remove(_ list: String, at i: Int) {
        switch list {
        case "favorites": var l = favorites; if l.indices.contains(i) { l.remove(at: i) }; reg.favorites = l
        case "smart": if reg.smart.indices.contains(i) { reg.smart.remove(at: i) }
        case "projects": if reg.projects.indices.contains(i) { reg.projects.remove(at: i) }
        default: return
        }
        save()
    }

    var projects: [Project] { reg.projects }

    /// Palette (T17): a folder becomes a project of its own (`id` nil) or one more folder of a project.
    func addFolder(_ folder: String, toProject id: String?) {
        guard let id, let i = reg.projects.firstIndex(where: { $0.id == id }) else {
            let n = add(folders: [folder], to: "projects")
            app?.noteStatus(n > 0 ? "«\((folder as NSString).lastPathComponent)» тепер проєкт — він у боковому меню, розділ «Проєкти»" : "Ця тека вже є в проєктах")
            onChange?()
            return
        }
        guard !reg.projects[i].folders.contains(folder) else { app?.noteStatus("Ця тека вже в проєкті «\(reg.projects[i].name)»"); return }
        reg.projects[i].folders.append(folder)
        save()
        onChange?()
        app?.noteStatus("Тека додана до проєкту «\(reg.projects[i].name)»")
    }

    func open(_ p: Project) {
        guard let app else { return }
        if let f = p.folders.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            app.active.go(URL(fileURLWithPath: f)); app.active.focusContent()
        } else { app.noteStatus("Тека проєкту «\(p.name)» зараз недоступна — диск у шухляді?") }
    }

    func projectMenu(for p: Project, at i: Int) -> NSMenu {
        let m = NSMenu()
        m.addItem(ClosureItem(title: "Прибрати з меню (теки на диску лишаються)", key: "") { [weak self] in self?.remove("projects", at: i) })
        return m
    }

    /// ForkLift's list again, adding only folders that are not here yet.
    func importForkLift() {
        let fl = ForkLift.favourites()
        guard !fl.isEmpty else {
            if ForkLift.blocked {
                app?.showInfo("Немає доступу до даних ForkLift",
                              "macOS не дає Rustlift читати дані інших програм. Відкрий Системні параметри → Приватність і безпека → Повний доступ до диска, увімкни Rustlift і перезапусти його. Для файлового менеджера це однаково корисно: тоді він бачить усі теки.")
            } else { app?.noteStatus("Улюблених ForkLift не знайдено") }
            return
        }
        var l = favorites
        let new = fl.filter { f in !l.contains { $0.path == f.path } }
        l += new
        reg.favorites = l
        save()
        app?.noteStatus(new.isEmpty ? "Усі улюблені ForkLift уже тут" : "Додано з ForkLift: \(new.count)")
    }

    // MARK: smart folders

    /// Opens the smart folder as a folder in a pane: the active one, or the other side from the menu.
    func openSmart(_ s: SmartFolder, otherSide: Bool = false) {
        guard let app, let active = app.active else { return }
        let pane = otherSide ? app.otherPane(of: active) : active
        SmartPane.folders = { [weak self] in self?.reg.smart ?? [] }
        if pane.tab.url == SmartPane.url(s) { pane.load(keepSelection: true) } else { pane.go(SmartPane.url(s)) }
        pane.activate()
    }

    func saveSearch(_ text: String, plan: Plan?) {
        guard let name = ask("Зберегти як розумну теку", "Запит: «\(text)». Назва в боковому меню:", text) else { return }
        reg.smart.append(SmartFolder(id: "s\(Int(Date().timeIntervalSince1970 * 1000))", name: name, query: text, plan: plan))
        save()
        refreshCounts()
    }

    func smartMenu(for s: SmartFolder) -> NSMenu {
        let m = NSMenu()
        m.addItem(ClosureItem(title: "Відкрити в іншій панелі", key: "") { [weak self] in self?.openSmart(s, otherSide: true) })
        m.addItem(ClosureItem(title: "Показати в пошуку", key: "") { [weak self] in self?.app?.search.runSaved(s.query, plan: s.plan) })
        m.addItem(.separator())
        m.addItem(ClosureItem(title: "Перейменувати…", key: "") { [weak self] in
            guard let self, let i = self.reg.smart.firstIndex(where: { $0.id == s.id }), let n = self.ask("Перейменувати розумну теку", "Назва:", s.name) else { return }
            self.reg.smart[i].name = n
            self.save()
        })
        m.addItem(ClosureItem(title: "Змінити запит…", key: "") { [weak self] in
            guard let self, let i = self.reg.smart.firstIndex(where: { $0.id == s.id }), let q = self.ask("Змінити запит", "Пиши, як у пошуку (\(HotKey.label)):", s.query) else { return }
            self.reg.smart[i].query = q
            self.reg.smart[i].plan = nil
            self.save()
            self.refreshCounts()
        })
        m.addItem(.separator())
        m.addItem(ClosureItem(title: "Прибрати з меню (на диску нічого не видаляється)", key: "") { [weak self] in
            self?.reg.smart.removeAll { $0.id == s.id }
            self?.save()
        })
        if let p = s.plan, !p.chips.isEmpty {
            m.addItem(.separator())
            let it = NSMenuItem(title: "План від Claude: " + p.chips.map { $0.joined(separator: ": ") }.joined(separator: " · "), action: nil, keyEquivalent: "")
            it.isEnabled = false
            m.addItem(it)
        }
        return m
    }

    /// Counts for every smart folder, off the main thread (dates like "за 30 днів" are recomputed each time).
    func refreshCounts() {
        let smart = reg.smart
        queue.async { [weak self] in
            var out: [String: Int] = [:]
            for s in smart {
                if let p = s.plan, let a = try? Core.runPlan(p, limit: 1) { out[s.id] = min(a.results.total, SmartPane.cap(s)) }
                else if let a = Core.assist(s.query, limit: 1) { out[s.id] = min(a.results.total, SmartPane.cap(s)) }
            }
            DispatchQueue.main.async { self?.counts = out; self?.onChange?() }
        }
    }

    // MARK: prompt

    /// Test hook (selftest): answers the name prompts instead of a modal window — (title, current value) → text or nil.
    var answer: ((String, String) -> String?)?

    private func ask(_ title: String, _ text: String, _ value: String) -> String? {
        if let answer { return answer(title, value).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        let f = NSTextField(string: value)
        f.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        a.accessoryView = f
        a.addButton(withTitle: "Гаразд")
        a.addButton(withTitle: "Скасувати")
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let v = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }
}

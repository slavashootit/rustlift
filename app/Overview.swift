// «Огляд» (2026-12-07): «Великі й забуті» — big files on the Mac nobody opened for 3 months, to move to a disk;
// «Кеш монтажу» — Resolve / Premiere / After Effects caches the programs make again, to clear.
import AppKit
import CoreServices

struct OvRow {
    var path: String
    var title: String
    var sub: String
    var size: UInt64
    var date: Date?
    var note = ""
}

enum OverviewScan {
    static let gig: UInt64 = 1 << 30
    /// «Не відкривали …»: days; 0 = any big file.
    static let periods: [(String, Int)] = [("понад місяць", 30), ("понад 3 місяці", 90), ("понад пів року", 182), ("будь-коли (усі великі)", 0)]
    static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    static func short(_ p: String) -> String { p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p }

    // MARK: big and forgotten

    /// Parts of the home folder that belong to programs: moving a file out of them breaks the program.
    static func skipped(_ p: String) -> Bool {
        let h = home
        if p.hasPrefix(h + "/Library/") || p.hasPrefix(h + "/.") || p.contains("/.Trash/") { return true }
        let bundles = [".app/", ".photoslibrary/", ".fcpbundle/", ".musiclibrary/", ".tvlibrary/", ".imovielibrary/", ".utm/", ".vmwarevm/", ".pvm/",
                       ".logicx/", ".band/", ".drp/", "/node_modules/", "/.git/", ".xcarchive/"]
        return bundles.contains { p.contains($0) }
    }

    /// When the file was last opened (Spotlight's «Last opened»), or changed, whichever is later.
    static func lastUsed(_ p: String, mtime: Date) -> Date {
        guard let item = MDItemCreate(nil, p as CFString),
              let d = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date else { return mtime }
        return max(d, mtime)
    }

    static func forgotten(cancel: InfoCancel) -> [OvRow] {
        var paths = spotlightBig()
        if paths.isEmpty { paths = walkBig(cancel: cancel) }
        var rows: [OvRow] = []
        for p in Set(paths) where !cancel.on && !skipped(p) {
            var st = stat()
            guard lstat(p, &st) == 0, st.st_mode & S_IFMT == S_IFREG, UInt64(st.st_size) >= gig else { continue }
            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            let used = lastUsed(p, mtime: mtime)
            rows.append(OvRow(path: p, title: (p as NSString).lastPathComponent, sub: short((p as NSString).deletingLastPathComponent),
                              size: UInt64(st.st_size), date: used))
        }
        return rows.sorted { $0.size > $1.size }
    }

    private static func spotlightBig() -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["-onlyin", home, "kMDItemFSSize >= \(gig)"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// Without Spotlight: walk the home folder (slower, tens of seconds).
    private static func walkBig(cancel: InfoCancel) -> [String] {
        var out: [String] = []
        let root = URL(fileURLWithPath: home)
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in true }) else { return [] }
        while !cancel.on, let u = e.nextObject() as? URL {
            let p = u.path
            if skipped(p + "/") { e.skipDescendants(); continue }
            var st = stat()
            if lstat(p, &st) == 0, st.st_mode & S_IFMT == S_IFREG, UInt64(st.st_size) >= gig { out.append(p) }
        }
        return out
    }

    // MARK: editing caches

    struct CacheKind { let app: String; let what: String }

    /// Folder name → whose cache it is. All of them the programs make again by themselves.
    static let cacheNames: [String: CacheKind] = [
        "CacheClip": CacheKind(app: "DaVinci Resolve", what: "кеш відтворення й рендер-кеш"),
        "ProxyMedia": CacheKind(app: "DaVinci Resolve", what: "проксі — Resolve зробить знову, але це довго"),
        "Media Cache Files": CacheKind(app: "Premiere / After Effects", what: "кеш медіа (аудіо й відео)"),
        "Media Cache": CacheKind(app: "Premiere / After Effects", what: "база кешу медіа"),
        "Peak Files": CacheKind(app: "Premiere / After Effects", what: "хвильки аудіо"),
        "Adobe Premiere Pro Video Previews": CacheKind(app: "Premiere", what: "прорахунок таймлайну (рендер-превʼю)"),
        "Adobe Premiere Pro Audio Previews": CacheKind(app: "Premiere", what: "прорахунок аудіо й хвильки"),
        "Team Projects Cache": CacheKind(app: "Premiere", what: "кеш командних проєктів"),
        "Adobe After Effects Disk Cache": CacheKind(app: "After Effects", what: "дисковий кеш"),
        "Disk Cache": CacheKind(app: "After Effects", what: "дисковий кеш"),
    ]

    static func cacheFolders() -> [(String, CacheKind)] {
        let h = home
        var found: [String: CacheKind] = [:]
        let fixed: [(String, String)] = [
            (h + "/Movies/CacheClip", "CacheClip"), (h + "/Movies/ProxyMedia", "ProxyMedia"),
            (h + "/Library/Application Support/Adobe/Common/Media Cache Files", "Media Cache Files"),
            (h + "/Library/Application Support/Adobe/Common/Media Cache", "Media Cache"),
            (h + "/Library/Application Support/Adobe/Common/Peak Files", "Peak Files"),
            (h + "/Library/Application Support/Adobe/Common/Team Projects Cache", "Team Projects Cache"),
        ]
        for (p, n) in fixed { found[p] = cacheNames[n] }
        // After Effects keeps its default disk cache per version.
        let ae = h + "/Library/Caches/Adobe/After Effects"
        for v in (try? FileManager.default.contentsOfDirectory(atPath: ae)) ?? [] { found[ae + "/" + v + "/Disk Cache"] = cacheNames["Disk Cache"] }
        // The same folders on the other disks, from the catalogs.
        for (name, kind) in cacheNames where name != "Disk Cache" {
            for hit in Core.search(name, limit: 300).hits where hit.is_dir && hit.name.precomposedStringWithCanonicalMapping == name {
                found[hit.path] = kind
            }
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let live = found.filter { fm.fileExists(atPath: $0.key, isDirectory: &isDir) && isDir.boolValue }
        // A cache folder inside another one is counted with the outer one.
        return live.filter { p, _ in !live.keys.contains { $0 != p && p.hasPrefix($0 + "/") } }.map { ($0.key, $0.value) }
    }

    static func caches(cancel: InfoCancel) -> [OvRow] {
        var rows: [OvRow] = []
        for (p, kind) in cacheFolders() where !cancel.on {
            let s = InfoScan.run([URL(fileURLWithPath: p)], cancel: cancel) { _ in }
            guard s.bytes > 0 else { continue }
            let where_ = p.hasPrefix("/Volumes/") ? p.split(separator: "/").dropFirst(1).first.map(String.init) ?? "" : "Мак"
            let proj = project(of: p)
            rows.append(OvRow(path: p, title: [kind.app, proj, where_].compactMap { $0 }.joined(separator: " · "), sub: short(p), size: s.bytes, date: s.newest,
                              note: kind.what + " · \(InfoScan.filesText(s.files))"))
        }
        return rows.sorted { $0.size > $1.size }
    }

    /// Caches under this size are only counted in the summary, not listed.
    static let smallCache: UInt64 = 5 << 20

    /// The project a cache folder belongs to: the nearest folder above it with a real name.
    static func project(of p: String) -> String? {
        let generic: Set<String> = ["project", "projects", "footage", "проект", "проєкт", "проєкти", "media", "cache", "volumes", "users", "movies", ""]
        var parts = p.split(separator: "/").map(String.init).dropLast()
        while let n = parts.popLast() {
            let key = n.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "!_ "))
            if parts.count <= 1 || n == FileManager.default.homeDirectoryForCurrentUser.lastPathComponent { return nil }
            if !generic.contains(key) && !key.hasPrefix("adobe ") && !key.hasSuffix(".prv") { return n }
        }
        return nil
    }

    static let editors: [(String, String)] = [
        ("com.blackmagic-design.DaVinciResolve", "DaVinci Resolve"), ("com.adobe.PremierePro", "Premiere Pro"), ("com.adobe.AfterEffects", "After Effects"),
    ]
    static func runningEditors() -> [String] {
        let ids = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        return editors.filter { e in ids.contains { $0.hasPrefix(e.0) } }.map(\.1)
    }
}

// MARK: - window

final class OverviewWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    enum Mode { case forgotten, cache }
    weak var app: AppDelegate?
    let mode: Mode
    private var all: [OvRow] = []
    private var rows: [OvRow] = []
    private let periodPop = NSPopUpButton()
    private var days: Int {
        let i = UserDefaults.standard.object(forKey: "forgottenPeriod") as? Int ?? 1
        return OverviewScan.periods[min(max(i, 0), OverviewScan.periods.count - 1)].1
    }
    private var checked: Set<String> = []
    private var cancel = InfoCancel()
    private var scanning = false

    private let summary = label("", T.ui(13, .medium), T.fg)
    private let empty = EmptyState()
    private let detail = label("", T.ui(11.5), T.muted)
    private let table = NSTableView()
    private let picked = label("", T.ui(11.5), T.fg2)
    private let mainBtn = NSButton(title: "", target: nil, action: nil)
    private let trashBtn = NSButton(title: "", target: nil, action: nil)
    private let againBtn = NSButton(title: "Перевірити знову", target: nil, action: nil)
    private let allBtn = NSButton(title: "Вибрати всі", target: nil, action: nil)
    private let destBtn = NSButton(title: "Змінити…", target: nil, action: nil)
    private let destL = label("", T.ui(11.5), T.muted)

    init(app: AppDelegate, mode: Mode) {
        self.mode = mode
        let w = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = mode == .forgotten ? "Великі й забуті" : "Кеш монтажу"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 760, height: 440)
        super.init(window: w)
        self.app = app
        build()
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func button(_ b: NSButton, _ a: Selector, large: Bool = false) {
        b.translatesAutoresizingMaskIntoConstraints = false; b.bezelStyle = .rounded
        b.controlSize = large ? .large : .small; b.target = self; b.action = a
    }

    private func build() {
        let root = Fill(T.bg)
        window!.contentView = root
        let top = Fill(T.chrome)
        let title = label(window!.title, T.ui(15, .semibold), T.fg)
        periodPop.removeAllItems()
        periodPop.addItems(withTitles: OverviewScan.periods.map { "Не відкривали " + $0.0 }.dropLast() + ["Усі великі, хоч і свіжі"])
        periodPop.selectItem(at: UserDefaults.standard.object(forKey: "forgottenPeriod") as? Int ?? 1)
        periodPop.translatesAutoresizingMaskIntoConstraints = false; periodPop.controlSize = .small; periodPop.font = T.ui(11.5)
        periodPop.target = self; periodPop.action = #selector(periodChanged)
        periodPop.isHidden = mode != .forgotten
        if mode != .forgotten { periodPop.widthAnchor.constraint(equalToConstant: 0).isActive = true }
        let hint = label(mode == .forgotten
                         ? "Файли від 1 ГБ у твоїй теці на Маці. Програми й їхні дані не чіпаються."
                         : "Кеш Resolve, Premiere й After Effects на всіх дисках. Програма зробить його знову сама — проєкти й футаж не зачіпаються.",
                         T.ui(11.5), T.muted)
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hint.toolTip = hint.stringValue
        button(againBtn, #selector(again))
        button(allBtn, #selector(toggleAll))
        [title, hint, periodPop, allBtn, againBtn].forEach(top.addSubview)
        let line = Fill(T.line)

        for (id, w) in [("check", 30.0), ("name", 520.0), ("size", 100.0), ("date", 130.0)] {
            let c = NSTableColumn(identifier: .init(id)); c.width = w
            c.resizingMask = id == "name" ? .autoresizingMask : []
            table.addTableColumn(c)
        }
        table.headerView = nil; table.backgroundColor = T.bg; table.rowHeight = 46
        table.intercellSpacing = .zero; table.selectionHighlightStyle = .regular
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(reveal)
        let scroll = NSScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.autohidesScrollers = true

        let foot = Fill(T.chrome)
        let footLine = Fill(T.line)
        button(mainBtn, #selector(mainAction), large: true)
        button(trashBtn, #selector(trashChecked), large: true)
        button(destBtn, #selector(chooseDest))
        trashBtn.isHidden = mode == .cache
        destBtn.isHidden = mode == .cache
        destL.isHidden = mode == .cache
        let note = label(mode == .forgotten
                         ? "Двічі клікни — показати в панелі. Перенесення — зі звіркою розміру; «У Кошик» можна повернути."
                         : "Очищення кладе вміст теки в Кошик (тека лишається). На зовнішньому диску місце звільниться після очищення Смітника.",
                         T.ui(10.5), T.muted)
        note.lineBreakMode = .byTruncatingTail
        [footLine, picked, destL, destBtn, mainBtn, trashBtn, note].forEach(foot.addSubview)

        [top, line, summary, detail, scroll, foot, empty].forEach(root.addSubview)
        let pad: CGFloat = 18
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor), top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor), top.heightAnchor.constraint(equalToConstant: 66),
            title.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 84), title.topAnchor.constraint(equalTo: top.topAnchor, constant: 10),
            hint.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: pad), hint.bottomAnchor.constraint(equalTo: top.bottomAnchor, constant: -10),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: top.trailingAnchor, constant: -pad),
            periodPop.trailingAnchor.constraint(equalTo: allBtn.leadingAnchor, constant: -8),
            allBtn.trailingAnchor.constraint(equalTo: againBtn.leadingAnchor, constant: -8), allBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor), periodPop.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            againBtn.trailingAnchor.constraint(equalTo: top.trailingAnchor, constant: -16), againBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            line.topAnchor.constraint(equalTo: top.bottomAnchor), line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            summary.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 12), summary.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: pad),
            summary.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -pad),
            detail.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 3), detail.leadingAnchor.constraint(equalTo: summary.leadingAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -pad),
            scroll.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 10), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: foot.topAnchor),
            foot.leadingAnchor.constraint(equalTo: root.leadingAnchor), foot.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            foot.bottomAnchor.constraint(equalTo: root.bottomAnchor), foot.heightAnchor.constraint(equalToConstant: 96),
            footLine.topAnchor.constraint(equalTo: foot.topAnchor), footLine.leadingAnchor.constraint(equalTo: foot.leadingAnchor),
            footLine.trailingAnchor.constraint(equalTo: foot.trailingAnchor), footLine.heightAnchor.constraint(equalToConstant: 1),
            picked.topAnchor.constraint(equalTo: foot.topAnchor, constant: 14), picked.leadingAnchor.constraint(equalTo: foot.leadingAnchor, constant: pad),
            picked.trailingAnchor.constraint(lessThanOrEqualTo: trashBtn.leadingAnchor, constant: -12),
            destL.topAnchor.constraint(equalTo: picked.bottomAnchor, constant: 5), destL.leadingAnchor.constraint(equalTo: picked.leadingAnchor),
            destBtn.centerYAnchor.constraint(equalTo: destL.centerYAnchor), destBtn.leadingAnchor.constraint(equalTo: destL.trailingAnchor, constant: 8),
            destBtn.trailingAnchor.constraint(lessThanOrEqualTo: trashBtn.leadingAnchor, constant: -12),
            note.leadingAnchor.constraint(equalTo: picked.leadingAnchor), note.bottomAnchor.constraint(equalTo: foot.bottomAnchor, constant: -12),
            note.trailingAnchor.constraint(lessThanOrEqualTo: foot.trailingAnchor, constant: -pad),
            mainBtn.trailingAnchor.constraint(equalTo: foot.trailingAnchor, constant: -pad), mainBtn.topAnchor.constraint(equalTo: foot.topAnchor, constant: 14),
            trashBtn.trailingAnchor.constraint(equalTo: mainBtn.leadingAnchor, constant: -10), trashBtn.centerYAnchor.constraint(equalTo: mainBtn.centerYAnchor),
        ])
        empty.isHidden = true
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -20),
            empty.widthAnchor.constraint(equalToConstant: 520),
        ])
        empty.onAction = { [weak self] in
            guard let self else { return }
            if self.mode == .forgotten && !self.all.isEmpty {
                self.periodPop.selectItem(at: OverviewScan.periods.count - 1)
                self.periodChanged()
            } else { self.scan() }
        }
        updatePicked()
    }

    // MARK: scan

    func show() {
        window?.makeKeyAndOrderFront(nil)
        if rows.isEmpty && !scanning { scan() }
    }

    @objc private func again() { scan() }

    private func scan() {
        cancel.on = true
        let token = InfoCancel()
        cancel = token
        scanning = true
        againBtn.isEnabled = false
        empty.isHidden = true
        summary.stringValue = mode == .forgotten ? "Шукаю великі файли…" : "Шукаю кеш на всіх дисках…"
        detail.stringValue = ""
        let mode = self.mode
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = mode == .forgotten ? OverviewScan.forgotten(cancel: token) : OverviewScan.caches(cancel: token)
            DispatchQueue.main.async {
                guard let self, !token.on else { return }
                self.scanning = false
                self.againBtn.isEnabled = true
                self.all = r
                self.applyPeriod()
            }
        }
    }

    @objc private func periodChanged() {
        UserDefaults.standard.set(periodPop.indexOfSelectedItem, forKey: "forgottenPeriod")
        applyPeriod()
    }

    private func applyPeriod() {
        let d = mode == .forgotten ? days : 0
        let limit = Date().addingTimeInterval(-Double(d) * 86400)
        rows = mode == .cache ? all.filter { $0.size >= OverviewScan.smallCache }
            : d == 0 ? all : all.filter { ($0.date ?? .distantPast) < limit }
        checked = checked.filter { p in rows.contains { $0.path == p } }
        table.reloadData()
        showSummary()
        updatePicked()
    }

    private func showSummary() {
        let total = rows.reduce(UInt64(0)) { $0 + $1.size }
        empty.isHidden = !rows.isEmpty
        if rows.isEmpty {
            summary.stringValue = ""
            detail.stringValue = ""
            if mode == .forgotten && !all.isEmpty {
                empty.show("checkmark.circle", "Забутих великих файлів немає",
                           "Великих файлів \(all.count) (\(T.size(all.reduce(0) { $0 + $1.size }))), але всі відкривали нещодавно.", button: "Показати всі великі")
            } else if mode == .forgotten {
                empty.show("checkmark.circle", "Великих файлів немає", "У твоїй теці на Маці нема файлів від 1 ГБ.", button: "Перевірити знову")
            } else {
                let tiny = all.reduce(UInt64(0)) { $0 + $1.size }
                empty.show("sparkles", "Кеш монтажу чистий",
                           tiny > 0 ? "Лишилась тільки дрібнота: \(T.size(tiny))." : "Ні Resolve, ні Premiere, ні After Effects нічого зайвого не тримають.", button: "Перевірити знову")
            }
            return
        }
        summary.stringValue = mode == .forgotten
            ? "\(rows.count) \(Convert.plural(rows.count)) · \(T.size(total)) можна винести з Мака"
            : "\(InfoScan.plural(rows.count, "тека", "теки", "тек")) кешу · \(T.size(total))"
        let running = mode == .cache ? OverviewScan.runningEditors() : []
        let small = all.filter { $0.size < OverviewScan.smallCache }
        let smallNote = mode == .cache && !small.isEmpty
            ? " Ще \(InfoScan.plural(small.count, "дрібна тека", "дрібні теки", "дрібних тек")) (\(T.size(small.reduce(0) { $0 + $1.size }))) не показую." : ""
        detail.stringValue = running.isEmpty
            ? (mode == .forgotten ? "Найбільші зверху. Дата — коли файл востаннє відкривали." : "Найбільші зверху. Дата — коли кеш востаннє поповнювався.")
            : "Зараз відкрито: \(running.joined(separator: ", ")). Закрий перед очищенням."
        detail.stringValue += smallNote
        detail.textColor = running.isEmpty ? T.muted : T.accent
    }

    // MARK: destination (shared with «Місце на дисках»)

    private var destination: URL? {
        let fm = FileManager.default
        if let s = UserDefaults.standard.string(forKey: "spaceDest"), s.hasPrefix("/Volumes/"), fm.fileExists(atPath: s) { return URL(fileURLWithPath: s) }
        return nil
    }

    @objc private func chooseDest() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Сюди"
        p.message = "Тека на іншому диску, куди перенести файли з Мака"
        p.directoryURL = destination ?? URL(fileURLWithPath: "/Volumes")
        p.beginSheetModal(for: window!) { [weak self] r in
            guard r == .OK, let u = p.url else { return }
            guard u.path.hasPrefix("/Volumes/") else {
                self?.app?.showInfo("Це той самий диск", "Тека «\(u.lastPathComponent)» на Маці: перенесення туди місця не звільнить. Обери теку на зовнішньому диску.")
                return
            }
            UserDefaults.standard.set(u.path, forKey: "spaceDest")
            self?.updatePicked()
        }
    }

    // MARK: actions

    private var chosen: [OvRow] { rows.filter { checked.contains($0.path) && FileManager.default.fileExists(atPath: $0.path) } }

    private func updatePicked() {
        let items = chosen
        let sum = items.reduce(UInt64(0)) { $0 + $1.size }
        let what = mode == .forgotten ? "\(items.count) \(Convert.plural(items.count))" : InfoScan.plural(items.count, "тека", "теки", "тек")
        picked.stringValue = items.isEmpty ? "Відміть галочками, що прибрати." : "Вибрано \(what) · \(T.size(sum))"
        if mode == .forgotten {
            mainBtn.title = items.isEmpty ? "Перенести на диск" : "Перенести \(items.count) · \(T.size(sum))"
            trashBtn.title = "У Кошик"
            trashBtn.isEnabled = !items.isEmpty
            destL.stringValue = destination.map { "Куди: \($0.path)" } ?? "Куди: обери теку на KINGSTON чи іншому диску"
            destL.textColor = destination == nil ? T.accent : T.muted
        } else {
            mainBtn.title = items.isEmpty ? "Очистити" : "Очистити \(items.count) · \(T.size(sum))"
        }
        mainBtn.isEnabled = !items.isEmpty
        let every = Set(rows.map(\.path))
        allBtn.title = !every.isEmpty && checked.isSuperset(of: every) ? "Зняти всі" : "Вибрати всі"
        allBtn.isEnabled = !every.isEmpty
    }

    @objc private func mainAction() { mode == .forgotten ? moveChecked() : clearChecked() }

    private func moveChecked() {
        guard let dest = destination else { chooseDest(); return }
        let urls = chosen.map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else { return }
        app?.transfer(urls, to: dest, kind: .move)
        forget(urls.map(\.path))
        picked.stringValue = "Переношу \(urls.count) \(Convert.plural(urls.count)) у «\(dest.lastPathComponent)»… Прогрес — у головному вікні."
    }

    @objc private func trashChecked() {
        let items = chosen
        guard !items.isEmpty, confirm("Покласти в Кошик \(items.count) \(Convert.plural(items.count))?",
                                      "\(T.size(items.reduce(0) { $0 + $1.size })). Їх можна повернути з Кошика, доки його не очищено.", "У Кошик") else { return }
        let n = app?.trash(items.map { URL(fileURLWithPath: $0.path) }) ?? 0
        if n > 0 { forget(items.map(\.path)) }
    }

    private func clearChecked() {
        let items = chosen
        guard !items.isEmpty else { return }
        let running = OverviewScan.runningEditors()
        let warn = running.isEmpty ? "" : "\n\nЗараз відкрито \(running.joined(separator: ", ")) — краще спершу закрий, інакше програма може тримати файли."
        guard confirm("Очистити кеш: \(T.size(items.reduce(0) { $0 + $1.size }))?",
                      "Вміст \(InfoScan.plural(items.count, "теки", "тек", "тек")) піде в Кошик, самі теки лишаться. Програма зробить кеш знову, коли знадобиться.\(warn)",
                      "Очистити") else { return }
        let fm = FileManager.default
        var urls: [URL] = []
        for r in items {
            let kids = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: r.path), includingPropertiesForKeys: nil, options: [])) ?? []
            urls += kids.filter { $0.lastPathComponent != ".DS_Store" }
        }
        guard !urls.isEmpty else { scan(); return }
        app?.trash(urls)
        checked = []
        scan()
    }

    private func forget(_ paths: [String]) {
        let gone = Set(paths)
        rows.removeAll { gone.contains($0.path) }
        all.removeAll { gone.contains($0.path) }
        checked.subtract(gone)
        table.reloadData()
        showSummary()
        updatePicked()
    }

    private func confirm(_ title: String, _ text: String, _ ok: String) -> Bool {
        let a = NSAlert()
        a.messageText = title; a.informativeText = text
        a.addButton(withTitle: ok); a.addButton(withTitle: "Скасувати")
        return a.runModal() == .alertFirstButtonReturn
    }

    @objc private func reveal() {
        let r = table.clickedRow
        guard rows.indices.contains(r), let app else { return }
        let p = rows[r].path
        let isDir = mode == .cache
        app.active.go(URL(fileURLWithPath: isDir ? p : (p as NSString).deletingLastPathComponent))
        if !isDir { app.active.select(paths: [p]) }
        app.window.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleAll() {
        let every = Set(rows.map(\.path))
        checked = !every.isEmpty && checked.isSuperset(of: every) ? [] : every
        table.reloadData()
        updatePicked()
    }

    @objc private func toggle(_ b: NSButton) {
        guard rows.indices.contains(b.tag) else { return }
        let p = rows[b.tag].path
        if b.state == .on { checked.insert(p) } else { checked.remove(p) }
        updatePicked()
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let v = NSView()
        switch col?.identifier.rawValue {
        case "check":
            let b = checkBox("", target: self, action: #selector(toggle(_:)))
            b.tag = row; b.state = checked.contains(r.path) ? .on : .off
            b.translatesAutoresizingMaskIntoConstraints = false
            b.setAccessibilityLabel("Вибрати \(r.title)")
            v.addSubview(b)
            NSLayoutConstraint.activate([b.centerXAnchor.constraint(equalTo: v.centerXAnchor, constant: 4), b.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
        case "name":
            let t = label(r.title, T.ui(13, .medium), T.fg)
            let s = label(r.note.isEmpty ? r.sub : r.note + " · " + r.sub, T.ui(11.5), T.muted)
            let icon = NSImageView()
            icon.image = NSWorkspace.shared.icon(forFile: r.path)
            icon.translatesAutoresizingMaskIntoConstraints = false
            [icon, t, s].forEach(v.addSubview)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4), icon.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 28), icon.heightAnchor.constraint(equalToConstant: 28),
                t.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), t.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -6),
                t.topAnchor.constraint(equalTo: v.topAnchor, constant: 6),
                s.leadingAnchor.constraint(equalTo: t.leadingAnchor), s.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -6),
                s.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 2),
            ])
        case "size":
            let l = label(T.size(r.size), T.digits(11.5, .semibold), T.fg)
            l.alignment = .right
            v.addSubview(l)
            NSLayoutConstraint.activate([l.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -10), l.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
        default:
            let l = label(r.date.map { Self.ago($0) } ?? "—", T.ui(11.5), T.muted)
            v.addSubview(l)
            NSLayoutConstraint.activate([l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 8), l.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
        }
        return v
    }

    static func ago(_ d: Date) -> String {
        let days = Int(Date().timeIntervalSince(d) / 86400)
        if days < 1 { return "сьогодні" }
        if days < 60 { return "\(InfoScan.plural(days, "день", "дні", "днів")) тому" }
        let m = days / 30
        if m < 24 { return "\(InfoScan.plural(m, "місяць", "місяці", "місяців")) тому" }
        let y = days / 365
        return "\(InfoScan.plural(y, "рік", "роки", "років")) тому"
    }
}

/// An empty list says what that means and offers the next step, in the middle of the window.
final class EmptyState: NSStackView {
    var onAction: (() -> Void)?
    private let icon = NSImageView()
    private let title = label("", T.ui(17, .semibold), T.fg)
    private let text = label("", T.ui(11.5), T.muted)
    private let button = NSButton(title: "", target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        orientation = .vertical
        alignment = .centerX
        spacing = 8
        icon.contentTintColor = T.accent
        text.lineBreakMode = .byTruncatingTail
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(tap)
        [icon, title, text, button].forEach(addArrangedSubview)
        setCustomSpacing(16, after: text)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ symbolName: String, _ head: String, _ sub: String, button name: String) {
        icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 34, weight: .light))
        title.stringValue = head
        text.stringValue = sub
        button.title = name
        isHidden = false
    }

    @objc private func tap() { onAction?() }
}

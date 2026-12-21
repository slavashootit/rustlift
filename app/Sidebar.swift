// Left sidebar: favourites and disks as cassettes (unplugged ones dashed, "у шухляді").
import AppKit

extension NSPasteboard.PasteboardType {
    /// A sidebar section or entry being dragged inside the sidebar (T15): "section:disks", "favorites:3".
    static let rustliftSidebar = NSPasteboard.PasteboardType("ua.slava.rustlift.sidebar")
}

final class Sidebar: NSView {
    var onOpen: ((URL) -> Void)?
    var onEject: ((URL) -> Void)?
    /// Right click on a cassette (T12: «Вийняти», «Відкрити», «Місце на диску»).
    var cassetteMenu: ((Volume) -> NSMenu?)?
    /// Cassettes by disk path and by catalog key, for the drawer animation.
    private var cassettes: [String: Cassette] = [:]
    private var byKey: [String: Cassette] = [:]
    /// While a cassette slides into the drawer, rebuilds wait (the unmount notice comes mid-animation).
    private var holding = false
    private var dirty = false
    var onSpace: ((Volume) -> Void)?
    /// "space" or "dupes": the overview windows.
    var onTool: ((String) -> Void)?
    weak var library: LibraryController? { didSet { rebuild() } }
    /// Jobs that wait for a disk (T9).
    weak var pending: PendingController? { didSet { rebuild() } }
    /// «Кошик збирання» row (T15).
    weak var shelf: ShelfController? { didSet { rebuild() } }
    /// Files dropped on a disk cassette: (files, disk top, move?).
    var onDrop: (([URL], URL, Bool) -> Void)?
    var current: URL? { didSet { rebuild() } }
    private let stack = NSStackView()
    private(set) var volumes: [Volume] = []
    /// Network folders that are mounted now (T33). Not disks of the catalog: never indexed, never put «у шухляду».
    private(set) var shares: [Share] = []
    /// «＋» in the «Диски» header: the «Підключитися до сервера» window.
    var onConnect: (() -> Void)?
    /// A saved server that is not connected, clicked.
    var onServer: ((String) -> Void)?
    var shareMenu: ((Share) -> NSMenu?)?
    var serverMenu: ((String) -> NSMenu?)?
    var onVolumesChanged: (([Volume]) -> Void)?
    var indexStatus: [String: IndexStatus] = [:] { didSet { rebuild() } }
    /// What each row is, for drag and drop inside the sidebar: (row, section, index in its list or nil for a header).
    private struct Slot { let view: NSView; let section: String; let index: Int? }
    private struct Drop { let kind: String; let slot: Slot; let after: Bool }
    private var slots: [Slot] = []
    private let dropLine = Fill(T.accent)

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = T.chrome.cgColor
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        addSubview(scroll)
        let border = Fill(T.line)
        addSubview(border)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: border.leadingAnchor),
            border.topAnchor.constraint(equalTo: topAnchor), border.bottomAnchor.constraint(equalTo: bottomAnchor),
            border.trailingAnchor.constraint(equalTo: trailingAnchor), border.widthAnchor.constraint(equalToConstant: 1),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        dropLine.translatesAutoresizingMaskIntoConstraints = true
        dropLine.isHidden = true
        addSubview(dropLine)
        registerForDraggedTypes([.rustliftSidebar, .fileURL])
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            nc.addObserver(self, selector: #selector(reloadVolumes), name: n, object: nil)
        }
        // Space freed outside Rustlift (Trash emptied in Finder, Terminal) sends no notification: look again
        // on return to the app and now and then while it is in front.
        NotificationCenter.default.addObserver(self, selector: #selector(refreshFreeSpace),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            if NSApp.isActive { self?.refreshFreeSpace() }
        }
        Servers.load()
        FTPBridge.load()
        reloadVolumes()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Free bytes of a local volume. exFAT and other non-APFS disks report 0 for "important usage".
    private static func freeBytes(_ v: URLResourceValues) -> UInt64 {
        let important = UInt64(max(v.volumeAvailableCapacityForImportantUsage ?? 0, 0))
        return important > 0 ? important : UInt64(max(v.volumeAvailableCapacity ?? 0, 0))
    }

    /// Rebuilds the sidebar only when some disk's free space moved noticeably. `volumes` holds no network folders.
    @objc private func refreshFreeSpace() {
        guard NSEvent.pressedMouseButtons == 0 else { return }
        let moved = volumes.contains { vol in
            guard vol.online else { return false }
            // A fresh URL each time: a URL keeps the resource values it has already read.
            let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
            guard let v = try? URL(fileURLWithPath: vol.path, isDirectory: true).resourceValues(forKeys: keys) else { return false }
            let now = Self.freeBytes(v)
            return max(now, vol.free) - min(now, vol.free) > 200_000_000
        }
        if moved { reloadVolumes() }
    }

    @objc func reloadVolumes() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeUUIDStringKey, .volumeTotalCapacityKey,
                                      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
                                      .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
                                      .volumeLocalizedFormatDescriptionKey, .volumeIsBrowsableKey, .volumeIsLocalKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let mountTypes = Dictionary(Servers.mountTable().map { ($0.on, $0.type) }, uniquingKeysWith: { $1 })
        var mounted: [Volume] = []
        let images = DiskImages.mounts()
        let throwaway = images.temporary
        for u in urls {
            // Network folders are left out before anything is asked of them: a silent server would hold the window.
            if Servers.remoteTypes[mountTypes[u.path] ?? ""] != nil { continue }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.volumeIsBrowsable ?? true else { continue }
            // Disk images attached from a temporary folder (test disks of the validators, installers being unpacked)
            // are not the user's disks: never listed, never remembered «у шухляді».
            if throwaway.contains(u.std.path) { continue }
            // A network folder is not a disk of the catalog: it gets its own rows under the disks (T33, `Servers.shares`).
            if u.path.hasPrefix("/System/Volumes") || !(v.volumeIsLocal ?? true) { continue }
            let free = Self.freeBytes(v)
            let isInternal = v.volumeIsInternal ?? (u.path == "/")
            mounted.append(Volume(uuid: v.volumeUUIDString ?? "", name: v.volumeName ?? u.lastPathComponent, path: u.path,
                                  total: UInt64(v.volumeTotalCapacity ?? 0), free: free,
                                  fs: v.volumeLocalizedFormatDescription ?? "",
                                  removable: !isInternal || (v.volumeIsEjectable ?? false) || (v.volumeIsRemovable ?? false),
                                  online: true, last_seen: 0, image: images.all.contains(u.std.path)))
        }
        volumes = Core.mergeVolumes(mounted)
        shares = Servers.shares()
        Trash.refresh()
        rebuild()
        onVolumesChanged?(volumes)
    }

    /// Section ids → their title in the sidebar and in the settings.
    static let sectionNames: [String: String] = [
        "favorites": "Улюблені", "projects": "Проєкти", "smart": "Розумні теки", "tools": "Огляд",
        "pending": "Чекають диск", "shelf": "Кошик збирання", "trash": "Смітник", "disks": "Диски",
    ]
    /// The feature a section needs (switched off → the section is not drawn).
    static func feature(of section: String) -> Feature? {
        switch section {
        case "pending": return .pending
        case "shelf": return .shelf
        default: return nil
        }
    }

    private func rebuild() {
        if holding { dirty = true; return }
        cassettes = [:]
        byKey = [:]
        slots = []
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let order = Prefs.s.sidebar.isEmpty ? Prefs.defaults.sidebar : Prefs.s.sidebar
        for sec in order where sec.shown && Prefs.on(Self.feature(of: sec.id)) {
            let before = stack.arrangedSubviews.count
            defer { if !Self.plain.contains(sec.id) { fold(sec.id, from: before) } }
            switch sec.id {
            case "favorites": favoritesSection()
            case "projects": projectsSection()
            case "smart": smartSection()
            case "tools": toolsSection()
            case "pending": pendingSection()
            case "shelf": shelfSection()
            case "trash": trashSection()
            case "disks":
                header("Диски", section: "disks", plus: ("Підключитися до сервера… (⌥⌘K)", { [weak self] in self?.onConnect?() }))
                // Unplugged disks are not drawn at all (the user, 2026-12-21); search and ⌘⇧M still know them.
                for v in volumes where v.online { cassette(v) }
                serverRows()
            default: break
            }
        }
    }

    func refresh() { rebuild() }

    /// Snapshots (T33): draw the section with these network folders instead of the real ones.
    func showShares(_ list: [Share]) { shares = list; rebuild() }

    /// Sections drawn as plain rows, without a header to fold or hide (the user, 2026-12-07).
    static let plain: Set<String> = ["trash", "smart"]

    /// A small gap in place of a header: still the section's slot, so the order of sections keeps working.
    private func gap(section: String) {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: 10).isActive = true
        stack.addArrangedSubview(v)
        slots.append(Slot(view: v, section: section, index: nil))
    }

    // MARK: folding (T20)

    static func folded(_ id: String) -> Bool { Prefs.s.ui.collapsed.contains(id) }

    static func toggleFold(_ id: String) {
        Prefs.update("sidebar") { s in
            if let i = s.ui.collapsed.firstIndex(of: id) { s.ui.collapsed.remove(at: i) } else { s.ui.collapsed.append(id) }
        }
    }

    /// A folded section keeps only its header: the rows drawn after it go.
    private func fold(_ id: String, from start: Int) {
        guard Self.folded(id), stack.arrangedSubviews.count > start + 1 else { return }
        let extra = Array(stack.arrangedSubviews[(start + 1)...])
        let gone = Set(extra.map(ObjectIdentifier.init))
        extra.forEach { $0.removeFromSuperview() }
        slots.removeAll { gone.contains(ObjectIdentifier($0.view)) }
        cassettes = cassettes.filter { !gone.contains(ObjectIdentifier($0.value)) }
        byKey = byKey.filter { !gone.contains(ObjectIdentifier($0.value)) }
    }

    /// Section ids in the order they are drawn now (selftest).
    var drawnSections: [String] { slots.filter { $0.index == nil }.map(\.section) }

    private func favoritesSection() {
        guard let lib = library else { return }
        header("Улюблені", section: "favorites", plus: ("Додати поточну теку активної панелі (⌃⌘T) — або перетягни сюди теку", { [weak lib] in lib?.addCurrentFolder() }))
        let fm = FileManager.default
        for (i, f) in lib.favorites.enumerated() {
            let url = URL(fileURLWithPath: f.path, isDirectory: true)
            let here = Servers.isRemote(f.path) || fm.fileExists(atPath: f.path)
            let onServer = !here && Servers.bridgeTarget(for: f.path) != nil
            // A favourite on an unplugged disk stays in the list but is not drawn until the disk is back.
            if !here && !onServer && f.path.hasPrefix("/Volumes/")
                && !fm.fileExists(atPath: "/Volumes/" + f.path.split(separator: "/")[1]) { continue }
            item(icon: LibraryController.icon(f), title: LibraryController.displayName(f), right: here ? "" : (onServer ? "сервер" : "у шухляді"), selected: here && isCurrent(url),
                 tip: (onServer ? "Тека на сервері: клік підключить сервер і відкриє її" : f.path.replacingOccurrences(of: fm.homeDirectoryForCurrentUser.path, with: "~"))
                     + "\nПеретягни — змінити порядок. Правий клік — перейменувати, прибрати з меню",
                 click: { [weak lib] in lib?.open(f) }, menu: { [weak lib] in lib?.menu(for: f) }, dim: !here, slot: ("favorites", i))
        }
    }

    private func projectsSection() {
        guard let lib = library else { return }
        header("Проєкти", section: "projects")
        if lib.projects.isEmpty {
            let l = label("Перетягни сюди теку проєкту", T.ui(11.5), T.off)
            stack.addArrangedSubview(l)
            slots.append(Slot(view: l, section: "projects", index: 0))
        }
        for (i, p) in lib.projects.enumerated() {
            item(icon: "folder.badge.person.crop", title: p.name, right: "", selected: p.folders.contains { isCurrent(URL(fileURLWithPath: $0, isDirectory: true)) },
                 tip: p.folders.joined(separator: "\n") + "\nПеретягни — змінити порядок. Правий клік — прибрати з меню",
                 click: { [weak lib] in lib?.open(p) }, menu: { [weak lib] in lib?.projectMenu(for: p, at: i) }, slot: ("projects", i))
        }
    }

    private func shelfSection() {
        guard let sh = shelf else { return }
        header("Кошик збирання", section: "shelf")
        let n = sh.state.rows.count
        item(icon: "tray", title: "Полиця", right: n > 0 ? "\(n)" : "", selected: false, tip: "Показати чи сховати полицю (⌘⇧B)",
             click: { [weak sh] in sh?.app?.toggleShelf() }, menu: nil)
    }

    /// T19: the trash — one row for every trash together: how full, opens as a folder.
    private func trashSection() {
        gap(section: "trash")
        let b = Trash.totalBadge()
        let url = Trash.home
        item(icon: b == "порожній" ? "trash" : "trash.fill", title: "Смітник", right: b, selected: isCurrent(url),
             tip: b == "?" ? Trash.noAccess : "Усе викинуте з Мака й дисків. Правий клік на файлі всередині — повернути чи видалити назавжди",
             click: { [weak self] in self?.onOpen?(url) }, menu: {
                let m = NSMenu()
                m.addItem(ClosureItem(title: "Відкрити", key: "") { [weak self] in self?.onOpen?(url) })
                m.addItem(ClosureItem(title: "Очистити Смітник…", key: "") { [weak self] in
                    let r = Trash.empty()
                    Trash.refresh()
                    self?.refresh()
                    (NSApp.delegate as? AppDelegate)?.allPanes.filter { Trash.isTrash($0.tab.url) }.forEach { $0.load() }
                    if !r.blocked.isEmpty { Trash.askAccess() }
                })
                return m
             })
    }

    private func toolsSection() {
        let tools = [Prefs.on(.space), Prefs.on(.dupes)]
        guard tools.contains(true) else { return }
        header("Огляд", section: "tools")
        if tools[0] {
            item(icon: "chart.pie", title: "Місце на дисках", right: "⌘⇧M", selected: false, tip: "Що з'їло місце на кожному диску, і відключеному теж",
                 click: { [weak self] in self?.onTool?("space") }, menu: nil)
            item(icon: "clock.badge.questionmark", title: "Великі й забуті", right: "", selected: false,
                 tip: "Файли від 1 ГБ на Маці, які не відкривали понад 3 місяці — винести на диск",
                 click: { [weak self] in self?.onTool?("forgotten") }, menu: nil)
            item(icon: "film.stack", title: "Кеш монтажу", right: "", selected: false,
                 tip: "Кеш Resolve, Premiere й After Effects на всіх дисках — програми зроблять його знову",
                 click: { [weak self] in self?.onTool?("cache") }, menu: nil)
        }
        if tools[1] {
            item(icon: "square.on.square", title: "Дублікати", right: "⌥⌘D", selected: false, tip: "Однакові файли на всіх дисках і скільки місця звільнить прибирання",
                 click: { [weak self] in self?.onTool?("dupes") }, menu: nil)
        }
    }

    private func pendingSection() {
        guard let pc = pending, !pc.tasks.isEmpty else { return }
        header("Чекають диск", section: "pending", count: "\(pc.tasks.count)")
        for t in pc.tasks {
            let b = PendingController.badge(t)
            item(icon: b.icon, title: PendingController.title(t), right: b.text, selected: false, tip: PendingController.tip(t),
                 click: { [weak pc] in pc?.click(t) }, menu: { [weak pc] in pc?.menu(for: t) }, tint: t.state == "attention" ? T.bad : (t.state == "running" ? T.accent : nil))
        }
    }

    private func smartSection() {
        guard let pc = library, !pc.reg.smart.isEmpty else { return }
        gap(section: "smart")
        for (i, s) in pc.reg.smart.enumerated() {
            let n = pc.counts[s.id].map { count(UInt64($0)) } ?? "…"
            item(icon: "line.3.horizontal.decrease.circle", title: s.name, right: n, selected: false,
                 tip: "Запит: \(s.query)\(s.plan != nil ? " (план від Claude)" : "")\nПеретягни — змінити порядок. Правий клік — змінити, прибрати з меню",
                 click: { [weak pc] in pc?.openSmart(s) }, menu: { [weak pc] in pc?.smartMenu(for: s) }, slot: ("smart", i))
        }
    }

    /// T33: connected network folders, then saved servers that are not connected (dimmed, one click to connect).
    private func serverRows() {
        for s in shares {
            let url = URL(fileURLWithPath: s.path, isDirectory: true)
            let address = URL(string: s.remote).map { Servers.display($0) } ?? ""
            item(icon: "externaldrive.connected.to.line.below", title: s.name, right: "", selected: isCurrent(url),
                 tip: "\(address.isEmpty ? s.path : address)\n\(s.path)\(s.fs.isEmpty ? "" : "\n" + s.fs)\nПравий клік — від'єднати, додати в обрані",
                 click: { [weak self] in self?.onOpen?(url) }, menu: { [weak self] in self?.shareMenu?(s) })
        }
        for address in Servers.state.favorites where Servers.mounted(address, in: shares) == nil {
            item(icon: "server.rack", title: Servers.title(address), right: "", selected: false,
                 tip: "\(address)\nНе підключено. Клік — підключити. Правий клік — прибрати з обраних",
                 click: { [weak self] in self?.onServer?(address) }, menu: { [weak self] in self?.serverMenu?(address) }, dim: true)
        }
    }

    private func item(icon: String, title: String, right: String, selected: Bool, tip: String,
                      click: @escaping () -> Void, menu: (() -> NSMenu?)?, dim: Bool = false, tint: NSColor? = nil, slot: (String, Int)? = nil) {
        let h = DragHit()
        h.baseColor = selected ? T.selSide : .clear
        h.hoverColor = T.hover
        h.onClick = click
        h.contextMenu = menu
        h.toolTip = tip.isEmpty ? nil : tip
        if let slot { h.payload = "\(slot.0):\(slot.1)" }
        h.setAccessibilityLabel(right.isEmpty ? title : "\(title), \(right)")
        h.setAccessibilityRole(.button)
        let ic = symbol(icon, 12, tint ?? (selected ? T.accent : (dim ? T.off : T.fg2)))
        let l = label(title, T.ui(13), dim ? T.muted : T.fg)
        let r = label(right, T.digits(10.5), tint ?? T.off)
        l.lineBreakMode = .byTruncatingMiddle
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        r.setContentCompressionResistancePriority(.required, for: .horizontal)
        [ic, l, r].forEach(h.addSubview)
        NSLayoutConstraint.activate([
            h.heightAnchor.constraint(equalToConstant: T.row(26)),
            ic.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 10), ic.centerYAnchor.constraint(equalTo: h.centerYAnchor),
            ic.widthAnchor.constraint(equalToConstant: 18),
            l.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), l.centerYAnchor.constraint(equalTo: h.centerYAnchor),
            l.trailingAnchor.constraint(lessThanOrEqualTo: r.leadingAnchor, constant: -6),
            r.trailingAnchor.constraint(equalTo: h.trailingAnchor, constant: -8), r.centerYAnchor.constraint(equalTo: h.centerYAnchor),
        ])
        stack.addArrangedSubview(h)
        h.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        if let slot { slots.append(Slot(view: h, section: slot.0, index: slot.1)) }
    }

    private func header(_ text: String, section: String, plus: (String, () -> Void)? = nil, count: String? = nil) {
        let l = label(text, T.ui(11.5, .semibold), T.muted)
        let wrap = DragHit()
        wrap.payload = "section:\(section)"
        let folded = Self.folded(section)
        wrap.toolTip = "Клік — \(folded ? "розгорнути" : "згорнути") розділ. Перетягни заголовок — змінити порядок розділів. Правий клік — сховати"
        wrap.onClick = { Sidebar.toggleFold(section) }
        wrap.accessibleName = "Розділ \(text), \(folded ? "згорнуто" : "розгорнуто")"
        // The chevron shows on hover or when folded (a folded section must look folded).
        let chev = symbol(folded ? "chevron.right" : "chevron.down", 8, T.off)
        chev.alphaValue = folded ? 1 : 0.55
        wrap.addSubview(chev)
        wrap.contextMenu = { [weak self] in self?.headerMenu(section) }
        wrap.setAccessibilityLabel("Розділ \(text)")
        if let count {
            let n = label(count, T.digits(10.5, .semibold), T.onAccent)
            n.alignment = .center
            n.wantsLayer = true; n.drawsBackground = true; n.backgroundColor = T.accent; n.layer?.cornerRadius = 3
            wrap.addSubview(n)
            NSLayoutConstraint.activate([
                n.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -8), n.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -4),
                n.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
            ])
        }
        if let plus {
            let b = Hit(); b.hoverColor = T.hover; b.toolTip = plus.0; b.onClick = plus.1; b.accessibleName = plus.0.components(separatedBy: " (").first
            b.setAccessibilityLabel(plus.0); b.setAccessibilityRole(.button)
            let ic = symbol("plus", 11, T.muted)
            b.addSubview(ic); wrap.addSubview(b)
            NSLayoutConstraint.activate([
                b.widthAnchor.constraint(equalToConstant: 20), b.heightAnchor.constraint(equalToConstant: 20),
                b.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -4), b.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -1),
                ic.centerXAnchor.constraint(equalTo: b.centerXAnchor), ic.centerYAnchor.constraint(equalTo: b.centerYAnchor),
            ])
        }
        wrap.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 10),
            l.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -4),
            chev.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: 5), chev.centerYAnchor.constraint(equalTo: l.centerYAnchor),
            wrap.heightAnchor.constraint(equalToConstant: 30),
        ])
        stack.addArrangedSubview(wrap)
        wrap.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        slots.append(Slot(view: wrap, section: section, index: nil))
    }

    private func headerMenu(_ section: String) -> NSMenu {
        let m = NSMenu()
        m.addItem(ClosureItem(title: Self.folded(section) ? "Розгорнути" : "Згорнути", key: "") { Sidebar.toggleFold(section) })
        m.addItem(ClosureItem(title: "Сховати розділ «\(Self.sectionNames[section] ?? section)»", key: "") {
            Prefs.update("sidebar") { s in if let i = s.sidebar.firstIndex(where: { $0.id == section }) { s.sidebar[i].shown = false } }
        })
        m.addItem(ClosureItem(title: "Налаштувати бічне меню…", key: "") { (NSApp.delegate as? AppDelegate)?.showSettings() })
        return m
    }

    private func isCurrent(_ url: URL) -> Bool { current?.std.path == url.std.path }

    // MARK: drag and drop inside the sidebar (T15)

    /// Where a drop at `p` (window coordinates) would land: the slot under it, and whether it goes after it.
    private func target(_ info: NSDraggingInfo) -> (Slot, Bool)? {
        let p = info.draggingLocation
        var best: (Slot, Bool)?
        for s in slots where s.view.window != nil {
            let r = s.view.convert(s.view.bounds, to: nil)
            if p.y <= r.maxY + 1 && p.y >= r.minY - 1 { return (s, p.y < r.midY) }
            if p.y < r.minY { best = (s, true) }
        }
        return best
    }

    private func payload(_ info: NSDraggingInfo) -> String? { info.draggingPasteboard.string(forType: .rustliftSidebar) }

    private func folders(_ info: NSDraggingInfo) -> [String] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { $0.hasDirectoryPath || (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map { $0.std.path }
    }

    /// What a drop would do: "section", "item" (same list), "add" (folders onto Улюблені/Проєкти), nil = nothing.
    private func plan(_ info: NSDraggingInfo) -> Drop? {
        guard let (slot, after) = target(info) else { return nil }
        if let p = payload(info) {
            let parts = p.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            if parts[0] == "section" { return Drop(kind: "section", slot: slot, after: after) }
            return parts[0] == slot.section ? Drop(kind: "item", slot: slot, after: after) : nil
        }
        if ["favorites", "projects"].contains(slot.section), !folders(info).isEmpty { return Drop(kind: "add", slot: slot, after: after) }
        return nil
    }

    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation { draggingUpdated(info) }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation {
        guard let pl = plan(info) else { dropLine.isHidden = true; return [] }
        let r = convert(pl.slot.view.convert(pl.slot.view.bounds, to: nil), from: nil)
        let y = pl.after ? r.minY - 1 : r.maxY - 1
        dropLine.frame = NSRect(x: 12, y: y, width: bounds.width - 24, height: 2)
        dropLine.isHidden = false
        return pl.kind == "add" ? .link : .move
    }
    override func draggingExited(_ info: NSDraggingInfo?) { dropLine.isHidden = true }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        dropLine.isHidden = true
        guard let pl = plan(info) else { return false }
        switch pl.kind {
        case "section":
            guard let from = payload(info)?.split(separator: ":").last.map(String.init) else { return false }
            moveSection(from, before: pl.slot.section, after: pl.after)
        case "item":
            guard let lib = library, let from = payload(info)?.split(separator: ":").last.flatMap({ Int($0) }), let at = pl.slot.index else { return false }
            lib.reorder(pl.slot.section, from: from, to: at + (pl.after ? 1 : 0))
        default:
            let at = pl.slot.index.map { $0 + (pl.after ? 1 : 0) } ?? 0
            let n = library?.add(folders: folders(info), to: pl.slot.section, at: at) ?? 0
            (NSApp.delegate as? AppDelegate)?.noteStatus(n > 0 ? "Додано в «\(Self.sectionNames[pl.slot.section] ?? "")»: \(n) — на диску нічого не змінилось" : "Ця тека вже тут")
        }
        return true
    }

    func moveSection(_ id: String, before target: String, after: Bool) { Prefs.moveSection(id, before: target, after: after) }

    private func cassette(_ v: Volume) {
        let url = URL(fileURLWithPath: v.path)
        let key = v.uuid.isEmpty ? "name:\(v.name)" : v.uuid
        let c = Cassette(online: v.online)
        c.baseColor = v.online && isCurrent(url) ? T.selSide : T.cassette
        c.hoverColor = v.online ? T.hover : T.cassette
        if v.online { c.onClick = { [weak self] in self?.onOpen?(url) } }
        if Prefs.on(.space) { c.onBar = { [weak self] in self?.onSpace?(v) } }
        c.contextMenu = { [weak self] in self?.cassetteMenu?(v) }
        cassettes[v.path] = c
        byKey[key] = c
        c.onDrop = { [weak self] urls, move in self?.onDrop?(urls, url, move) }
        c.dropHint = v.online ? "Скопіювати в корінь «\(v.name)» (⌘ — перенести)" : "«\(v.name)» у шухляді: завдання дочекається диска"
        c.toolTip = v.online ? "\(v.path)\n\(v.fs)" : "Диск не підключено. Востаннє бачили \(T.dateFmt.string(from: Date(timeIntervalSince1970: TimeInterval(v.last_seen))))"
        let ic = symbol(v.removable ? "externaldrive" : "internaldrive", 13, v.online ? T.fg2 : T.off)
        let name = label(v.name, T.ui(13, .medium), v.online ? T.fg : T.muted)
        let sub: String
        if v.online {
            let fsName = v.fs.lowercased().contains("exfat") ? "exFAT, " : ""
            sub = "\(fsName)\(T.size(v.free)) вільно"
        } else {
            sub = "у шухляді з \(T.dayFmt.string(from: Date(timeIntervalSince1970: TimeInterval(v.last_seen))))"
        }
        let st = indexStatus[v.uuid.isEmpty ? "name:\(v.name)" : v.uuid]
        // At rest only the free space; the catalog is mentioned just while the disk is being read.
        let scanning = st?.scanning == true
        let subText = scanning ? "\(T.size(v.free)) вільно · індексую…" : sub
        let subL = label(subText, T.ui(11.5), scanning ? T.accent : T.muted)
        if Prefs.on(.space) { c.toolTip = (c.toolTip ?? "") + "\nКлік по смузі — місце на диску (⌘⇧M)" }
        c.fraction = v.total > 0 ? CGFloat(v.total - min(v.free, v.total)) / CGFloat(v.total) : 0
        [ic, name, subL].forEach(c.addSubview)
        NSLayoutConstraint.activate([
            c.heightAnchor.constraint(equalToConstant: 56),
            ic.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 10), ic.topAnchor.constraint(equalTo: c.topAnchor, constant: 10),
            ic.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), name.topAnchor.constraint(equalTo: c.topAnchor, constant: 7),
            name.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -30),
            subL.leadingAnchor.constraint(equalTo: name.leadingAnchor), subL.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            subL.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor, constant: -10),
        ])
        let waiting = Prefs.on(.pending) ? (pending?.waiting(for: key) ?? 0) : 0
        if !v.online && waiting > 0 {
            let tag = label("⧗ \(waiting)", T.digits(10.5, .semibold), T.onAccent)
            tag.alignment = .center
            tag.wantsLayer = true; tag.drawsBackground = true; tag.backgroundColor = T.accent; tag.layer?.cornerRadius = 3
            tag.toolTip = "\(waiting) \(waiting == 1 ? "завдання чекає" : "завдань чекають") цей диск: стартують самі, щойно його підключиш"
            c.addSubview(tag)
            NSLayoutConstraint.activate([
                tag.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -8), tag.topAnchor.constraint(equalTo: c.topAnchor, constant: 8),
                tag.widthAnchor.constraint(greaterThanOrEqualToConstant: 26),
            ])
        }
        if v.online && v.removable && Prefs.on(.eject) {
            let ej = Hit()
            ej.hoverColor = T.hover
            ej.radius = 4
            ej.toolTip = v.fs.lowercased().contains("exfat")
                ? "Безпечно вийняти (⌘E). exFAT не можна висмикувати без ⏏ — може зламатися таблиця файлів"
                : "Безпечно вийняти (⌘E)"
            ej.onClick = { [weak self] in self?.onEject?(url) }
            ej.accessibleName = "Вийняти «\(v.name)»"
            ej.setAccessibilityLabel("Безпечно вийняти \(v.name)"); ej.setAccessibilityRole(.button)
            let e = symbol("eject", 11, T.muted)
            ej.addSubview(e)
            c.addSubview(ej)
            NSLayoutConstraint.activate([
                ej.widthAnchor.constraint(equalToConstant: 22), ej.heightAnchor.constraint(equalToConstant: 22),
                ej.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -6), ej.topAnchor.constraint(equalTo: c.topAnchor, constant: 7),
                e.centerXAnchor.constraint(equalTo: ej.centerXAnchor), e.centerYAnchor.constraint(equalTo: ej.centerYAnchor),
            ])
        }
        let gap = NSView(); gap.translatesAutoresizingMaskIntoConstraints = false
        gap.heightAnchor.constraint(equalToConstant: 4).isActive = true
        stack.addArrangedSubview(c)
        stack.addArrangedSubview(gap)
        c.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
    }
}

/// A disk drawn as a cassette: border, fill bar along the bottom; dashed when unplugged.
final class Cassette: Hit {
    let online: Bool
    var fraction: CGFloat = 0
    /// Files dropped on the cassette (T9): (files, move?).
    var onDrop: (([URL], Bool) -> Void)? { didSet { registerForDraggedTypes([.fileURL]) } }
    var dropHint = ""
    private var dropping = false { didSet { needsDisplay = true } }
    private func files(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    private func op(_ info: NSDraggingInfo) -> NSDragOperation {
        guard onDrop != nil, !files(info).isEmpty else { return [] }
        return NSEvent.modifierFlags.contains(.command) ? .move : .copy
    }
    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        let o = op(info); dropping = !o.isEmpty
        if dropping { toolTip = dropHint }
        return o
    }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation { op(info) }
    override func draggingExited(_ info: NSDraggingInfo?) { dropping = false }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        dropping = false
        let urls = files(info)
        guard !urls.isEmpty else { return false }
        onDrop?(urls, op(info) == .move)
        return true
    }
    /// Click on the fill bar: what takes the space.
    var onBar: (() -> Void)?
    override func mouseUp(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if p.y < 16, bounds.contains(p), let onBar { onBar() } else { super.mouseUp(with: e) }
    }
    init(online: Bool) { self.online = online; super.init(frame: .zero); radius = 4 }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) {
        super.draw(r)
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        box.lineWidth = 1
        if !online { box.setLineDash([4, 3], count: 2, phase: 0) }
        (dropping ? T.accent : T.line).setStroke(); box.stroke()
        let track = NSRect(x: 10, y: 7, width: bounds.width - 20, height: 3)
        T.track.setFill(); track.fill()
        (online ? T.accent : T.off).setFill()
        NSRect(x: track.minX, y: track.minY, width: track.width * min(max(fraction, 0), 1), height: 3).fill()
    }
    override var isFlipped: Bool { false }
}

extension Sidebar {
    /// Keeps the cassettes as they are while a disk is being ejected (the unmount notice must not redraw them
    /// before the drawer animation). `release` draws whatever changed meanwhile.
    func hold() { holding = true }
    func release() {
        holding = false
        if dirty { dirty = false; rebuild() }
    }

    /// The ejected disks' cassettes slide left and fade («into the drawer»), then the dashed «у шухляді» cassette
    /// fades in at the same place. With «Зменшити рух» only a short fade.
    func animateEject(_ paths: [String]) {
        let keys = paths.compactMap { p in volumes.first { $0.path == p }.map { $0.uuid.isEmpty ? "name:\($0.name)" : $0.uuid } }
        let views = paths.compactMap { cassettes[$0] }
        guard !views.isEmpty else { reloadVolumes(); return }
        holding = true
        let reduce = T.reduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduce ? T.motion.fade : T.motion.drawer
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            for v in views {
                v.animator().alphaValue = 0.15
                if !reduce, let layer = v.layer {
                    let slide = CABasicAnimation(keyPath: "transform.translation.x")
                    slide.fromValue = 0; slide.toValue = -28
                    slide.duration = T.motion.drawer
                    slide.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    slide.fillMode = .forwards; slide.isRemovedOnCompletion = false
                    layer.add(slide, forKey: "drawer")
                }
            }
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.holding = false
            self.dirty = false
            self.reloadVolumes()
            for k in keys {
                guard let c = self.byKey[k] else { continue }
                c.alphaValue = 0.2
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = T.motion.fade
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    c.animator().alphaValue = 1
                }
            }
        })
    }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// A sidebar row that can be dragged to a new place in the sidebar (T15).
final class DragHit: Hit, NSDraggingSource {
    var payload: String?
    private var start: NSPoint?
    override func mouseDown(with e: NSEvent) { start = e.locationInWindow }
    override func mouseDragged(with e: NSEvent) {
        guard let payload, let s = start, hypot(e.locationInWindow.x - s.x, e.locationInWindow.y - s.y) > 4 else { return }
        start = nil
        let item = NSPasteboardItem()
        item.setString(payload, forType: .rustliftSidebar)
        let d = NSDraggingItem(pasteboardWriter: item)
        let img = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) { cacheDisplay(in: bounds, to: rep); img.addRepresentation(rep) }
        d.setDraggingFrame(bounds, contents: img)
        beginDraggingSession(with: [d], event: e, source: self)
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
}

/// Mounted disk images and where their image file lives (`hdiutil info -plist`).
enum DiskImages {
    static let tempRoots = ["/private/var/folders/", "/var/folders/", "/private/tmp/", "/tmp/", NSTemporaryDirectory()]

    static func isTemporary(_ imagePath: String) -> Bool { tempRoots.contains { imagePath.hasPrefix($0) } }

    /// Mount points of images whose file sits in a temporary folder.
    static func temporaryMounts() -> Set<String> { mounts().temporary }

    /// Mount points of every attached disk image (`all`) and of those whose file is in a temporary folder.
    static func mounts() -> (all: Set<String>, temporary: Set<String>) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["info", "-plist"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return ([], []) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (mounts(fromPlist: data, onlyTemporary: false), mounts(fromPlist: data))
    }

    static func mounts(fromPlist data: Data, onlyTemporary: Bool = true) -> Set<String> {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [] }
        var out = Set<String>()
        for im in images {
            guard let path = im["image-path"] as? String, !onlyTemporary || isTemporary(path) else { continue }
            for e in im["system-entities"] as? [[String: Any]] ?? [] {
                if let mp = e["mount-point"] as? String { out.insert(URL(fileURLWithPath: mp).std.path) }
            }
        }
        return out
    }
}

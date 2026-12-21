// Rustlift: window, toolbar, status bar, menu, jobs and undo.
import AppKit
import Combine
import Quartz

enum Undo {
    case copy([String])                 // created copies → trash them
    case convert([String])              // converted results → trash them (T14)
    case move([(String, String)])        // (from, to) → move back
    case rename(String, String)          // (old, new) → rename back
    case renames([[String]])             // batch rename or Windows fix (T11): [old, new] pairs → back, all-or-nothing
    case mkdir(String)                   // created folder → trash it
    case pasted(String)                  // text document made from the clipboard → trash it
    case gather(String, [(String, String)])  // new folder with the selection (T30) → move back, remove the folder
    case trash([(String, URL)])          // (original, item in Trash) → put back
}

final class MainWindow: NSWindow, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var items: () -> [URL] = { [] }
    /// Arrow keys pressed while Quick Look is in front: move the selection in the list behind it, as Finder does.
    var step: (NSEvent) -> Bool = { _ in false }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items().count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt i: Int) -> QLPreviewItem! { items()[i] as NSURL }
    func previewPanel(_ panel: QLPreviewPanel!, handle e: NSEvent!) -> Bool {
        if e.type == .keyDown, e.keyCode == 49 { panel.orderOut(nil); return true }
        // Several files selected: Quick Look pages through them itself. One file: walk the folder.
        if e.type == .keyDown, items().count <= 1, [123, 124, 125, 126].contains(e.keyCode) { return step(e) }
        return false
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, PaneHost {
    var window: MainWindow!
    var left: Pane!
    var right: Pane!
    var active: Pane!
    // Rebuilt when the look changes (T15): colours and sizes are baked into views when they are made.
    private(set) var sidebar: Sidebar!
    private(set) var search = SearchController()
    private(set) var jump = JumpController()
    private(set) var palette = PaletteController()
    private var hotKey: HotKey?
    private var indexTimer: Timer?
    private var statusLeft = label("", T.digits(11.5), T.muted)
    private var statusJob = StatusLabel()
    /// FSEvents for the search index's live layer (T28): independent of the «Що змінилось» switch.
    private let indexLive = LiveChanges()
    private var activityPill: ActivityPill!
    private let activityPanel = ActivityPanel()
    private var activityExpiry: Timer?
    /// The finished jobs, newest first (the queue popover lists them).
    private(set) var activityLog: [String] = []
    /// Progress of something that is not a core job (Drive upload), 0…1; nil = none.
    var externalProgress: Double? { didSet { refreshActivity() } }
    private var wasRunning = false
    private var statusRight = label("", T.digits(11.5), T.muted)
    private var progress = ProgressBar()
    private(set) var viewSegView = NSStackView()
    private var undoStack: [Undo] = []
    private var jobs: [(id: UInt64, kind: Core.Kind, dest: URL)] = []
    private var jobTimer: Timer?
    private var space: SpaceWindow?
    private var dupes: DupesWindow?
    private var settingsWin: SettingsWindow?
    private var split: NSSplitView!
    private(set) var toolbarCtl: ToolbarController!
    let library = LibraryController()
    let pending = PendingController()
    let ejector = EjectController()
    let changes = ChangesController()
    let shelf = ShelfController()
    let offload = OffloadController()  // T26: розвантаження картки
    private var shelfWidth: NSLayoutConstraint!
    let revealHandler = RevealHandler()
    /// Folders opened before the window exists (Rustlift launched by opening a folder) wait here.
    private var pendingOpen: [URL] = []

    /// Folders and files from the system (Rustlift as the default folder viewer, T22).
    func application(_ sender: NSApplication, open urls: [URL]) {
        guard window != nil, left != nil else { pendingOpen += urls; return }
        DefaultViewer.open(urls, in: self)
    }
    private(set) var shelfShown = false

    /// Self-update from GitHub Releases (same file as in our other apps). Only a release signed with the author's
    /// certificate is ever installed; a fork puts its own certificate hash here.
    static var updateWatch: Any?
    @MainActor static let updater = Updater(.init(repo: "slavashootit/rustlift", bundleID: "ua.slava.rustlift",
                                       releaseCertificates: ["03b66a4abc6988ca939e8c8c9cb3a3b3593a3b5a"], assetSuffix: ".zip"))

    func applicationDidFinishLaunching(_ n: Notification) {
        FTPBridge.startup()
        let env = ProcessInfo.processInfo.environment
        // RUSTLIFT_SETTINGS: another settings file (checks of the look without touching the real one).
        let prefsNote = Prefs.load(env["RUSTLIFT_SETTINGS"] ?? Core.settingsFile)
        // A window snapshot (validator) writes nothing real: throwaway history and disk registry, no indexing.
        let snapshot = env["RUSTLIFT_SNAPSHOT_WINDOW"] != nil
        if snapshot {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rustlift-winsnap-\(getpid())")
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            Core.volumesRegistry = tmp.appendingPathComponent("volumes.json").path
        }
        applyAppearance()
        makeViews()
        if env["RUSTLIFT_SNAPSHOT_WINDOW"] == nil && env["RUSTLIFT_NO_UPDATE"] == nil { MainActor.assumeIsolated {
            Self.updater.onInstallFailed = { [weak self] _, reason in self?.showError(reason) }
            Self.updater.beforeRelaunch = { [weak self] in self?.saveSession() }
            Self.updater.start()
            // «Є оновлення» in the status line as soon as a check finds one.
            Self.updateWatch = Self.updater.$available.receive(on: DispatchQueue.main).sink { [weak self] r in
                if let r { self?.note("Є оновлення Rustlift \(r.version): меню Rustlift → «Перевірити оновлення…»") }
            }
        } }
        Core.navOpen(snapshot ? FileManager.default.temporaryDirectory.appendingPathComponent("rustlift-winsnap-\(getpid())/history.json").path : Core.historyFile)
        NSApp.mainMenu = Actions.buildMenu(Actions.all(self))
        // T24: the tabs as they were at the last quit; the first start after a Mac restart — Downloads on both sides.
        let start = SessionState.restore()
        left = Pane(start: start.left.tabs[0])
        right = Pane(start: start.right.tabs[0])
        left.setTabs(start.left.tabs); left.selectTab(start.left.index)
        right.setTabs(start.right.tabs); right.selectTab(start.right.index)
        left.presetKey = "left"; right.presetKey = "right"
        left.host = self
        right.host = self
        makeWindow()
        toolbarCtl = ToolbarController(app: self)
        buildContent()
        restoreTornWindows()
        shelf.open()
        NotificationCenter.default.addObserver(forName: Prefs.changed, object: nil, queue: .main) { [weak self] n in
            self?.prefsChanged(n.object as? String ?? "")
        }
        // «Як у системі»: follow macOS switching between light and dark.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
            guard Prefs.s.look.theme == "system" else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { T.reload(); self?.rebuildUI() }
        }
        // Catalogs take ~0.3 s to load: do it off the main thread, then refresh stale disks.
        DispatchQueue.global(qos: .userInitiated).async {
            Core.indexInit()
            Core.projectsSource(file: Core.projectsFile, root: Core.projectsRoot)
            // T28: new and deleted files reach the search at once, not at the next rescan.
            if !snapshot {
                let q = DispatchQueue(label: "rustlift.indexlive", qos: .utility)
                self.indexLive.onBatch = { paths in q.async { Core.indexLive(paths) } }
                self.indexLive.start([FileManager.default.homeDirectoryForCurrentUser.path, "/Volumes"])
            }
            _ = Core.projectsSuggest("#") // reads the projects once, so the first # is instant
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.library.load()
                guard !snapshot else { return }
                self.indexVolumes(self.sidebar.volumes, force: false)
                if Prefs.on(.pending) { self.pending.open() }
                if Prefs.on(.changes) { self.changes.start() }
                self.offload.volumesChanged(self.sidebar.volumes)  // T26: cards already plugged in
            }
        }
        hotKey = HotKey { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.window.makeKeyAndOrderFront(nil)
            self?.jump.hide()
            self?.palette.hide()
            self?.search.focus()
        }
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            guard let self, !self.search.panel.isHidden, e.window === self.window else { return e }
            let p = e.locationInWindow
            let inPanel = self.search.panel.convert(self.search.panel.bounds, to: nil).contains(p)
            let inBox = self.search.box.convert(self.search.box.bounds, to: nil).contains(p)
            if !inPanel && !inBox { self.search.hide() }
            return e
        }
        Mouse.install(self)
        TitleBarClick.install()
        revealHandler.app = self
        DefaultViewer.installRevealHandler(revealHandler)
        paneActivated(left)
        left.activate()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if !prefsNote.isEmpty { note(prefsNote) }
        if !pendingOpen.isEmpty { DefaultViewer.open(pendingOpen, in: self); pendingOpen = [] }
        // RUSTLIFT_SNAPSHOT_WINDOW=file.png: draw the whole window (toolbar included) into a PNG and quit.
        if let out = env["RUSTLIFT_SNAPSHOT_WINDOW"] {
            // RUSTLIFT_SNAPSHOT_CHANGE=1: change the look and switch features off while running (the live rebuild path).
            if env["RUSTLIFT_SNAPSHOT_CHANGE"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.showSettings()
                    Prefs.update("look") { $0.look.theme = "light"; $0.look.accent = "teal"; $0.look.density = "roomy" }
                    Prefs.set(.shelf, false)
                    Prefs.set(.media, false)
                    self?.window.makeKeyAndOrderFront(nil)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                if let v = self?.window.contentView?.superview, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                }
                try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("rustlift-winsnap-\(getpid())"))
                NSApp.terminate(nil)
            }
        }
        if let f = ProcessInfo.processInfo.environment["RUSTLIFT_WINDOW_ID_FILE"] {
            try? String(window.windowNumber).write(toFile: f, atomically: true, encoding: .utf8)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }

    /// Quitting closes the windows one by one: the session is written first and then frozen, or the closing torn
    /// windows would be saved as «gone».
    private var terminating = false
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        saveSession()
        terminating = true
        return .terminateNow
    }

    func applicationWillTerminate(_ n: Notification) {
        FTPBridge.shutdown()
        // An empty side shelf is 240 pt of nothing: the next launch starts without it (⌘B or the toolbar button brings it back).
        if shelfShown, Prefs.s.ui.shelf != "top", shelf.state.rows.isEmpty { UserDefaults.standard.set(false, forKey: "shelfShown") }
    }

    /// Tabs of both panes → UserDefaults (on quit and after every change: a killed app or a power cut keeps them too).
    func saveSession() {
        guard !terminating, let left, let right, ProcessInfo.processInfo.environment["RUSTLIFT_SNAPSHOT_WINDOW"] == nil else { return }
        SessionState.save(left: (left.tabURLs, left.tabIndex), right: (right.tabURLs, right.tabIndex))
        SessionState.saveTorn(TabDrag.windows.map { ($0.pane.tabURLs, $0.pane.tabIndex, $0.frame) })
    }

    /// Windows torn off the tabs last time come back where they stood, with their tabs.
    func restoreTornWindows() {
        for t in SessionState.restoreTorn() {
            let w = TornWindow(tab: Tab(t.tabs[0]), at: .zero)
            w.pane.setTabs(t.tabs); w.pane.selectTab(t.index)
            w.setFrame(t.frame, display: false)
            TabDrag.windows.append(w)
            w.orderFront(nil)
        }
    }

    // MARK: settings (T15)

    func applyAppearance() {
        switch Prefs.s.look.theme {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
        T.reload()
    }

    func showSettings(tab: String? = nil) {
        if settingsWin == nil { settingsWin = SettingsWindow(app: self) }
        settingsWin?.show(tab: tab.flatMap { id in SettingsWindow.tabs.firstIndex { $0.0 == id } })
    }

    private func prefsChanged(_ section: String) {
        switch section {
        case "look":
            applyAppearance()
            rebuildUI()
            settingsWin?.rebuild()
        case "toolbar":
            let now = toolbarCtl.toolbar.items.map { ToolbarController.id($0.itemIdentifier) }
            if now != Prefs.s.toolbar.filter({ Prefs.on(Actions.toolbarFeature($0)) }) { toolbarCtl.apply() }
        case "sidebar":
            sidebar.refresh()
        case "features":
            featuresChanged()
        case "columns":
            for p in allPanes { p.applyColumns() }
        case "shelf":
            rebuildUI()
            note(Prefs.s.ui.shelf == "top" ? "Кошик збирання — смугою зверху" : "Кошик збирання — праворуч")
        default: break
        }
    }

    /// A feature switched on or off: menus, buttons, sidebar and background work follow at once.
    private func featuresChanged() {
        NSApp.mainMenu = Actions.buildMenu(Actions.all(self))
        toolbarCtl.apply()
        if Prefs.on(.changes) { changes.start() } else { changes.stop() }
        if Prefs.on(.pending) { pending.open() } else { pending.pause() }
        if !Prefs.on(.shelf), shelfShown { toggleShelf() }
        if !Prefs.on(.media) { for p in [left!, right!] where p.tab.mode == .media { p.setMode(.list) } }
        sidebar.refresh()
        left.load(keepSelection: true)
        right.load(keepSelection: true)
        rebuildViewSeg()
    }

    /// Makes the window content again with the current colours, sizes and features; tabs and folders stay.
    func rebuildUI() {
        guard window != nil else { return }
        let saved = [left!, right!].map { ($0.tabURLs, $0.tabIndex, $0.tab.mode) }
        let wasRight = active === right
        let idx = sidebar.indexStatus
        left = Pane(start: saved[0].0[saved[0].1])
        right = Pane(start: saved[1].0[saved[1].1])
        left.presetKey = "left"; right.presetKey = "right"
        for (p, st) in zip([left!, right!], saved) {
            p.host = self
            p.setTabs(st.0)
            p.selectTab(st.1)
            if st.2 != .list, Prefs.on(.media) || st.2 != .media { p.setMode(st.2) }
        }
        jump.hide()
        palette.hide()
        makeViews()
        sidebar.indexStatus = idx
        progress.isHidden = jobs.isEmpty
        space?.close(); space = nil
        dupes?.close(); dupes = nil
        changes.dropWindow()
        window.backgroundColor = T.bg
        buildContent()
        shelf.view.reload()
        active = nil
        paneActivated(wasRight && !right.isHidden ? right : left)
        active.activate()
    }

    /// The views whose colours and sizes are fixed when made: made again after the settings are read or the look changes.
    private func makeViews() {
        sidebar = Sidebar()
        search = SearchController()
        jump = JumpController()
        palette = PaletteController()
        shelf.view = ShelfView()
        shelf.view.ctl = shelf
        statusLeft = label("", T.ui(11.5), T.muted)
        statusJob = StatusLabel()
        statusJob.onChange = { [weak self] in self?.refreshActivity() }
        statusRight = label("", T.digits(11.5), T.muted)
        progress = ProgressBar()
        viewSegView = NSStackView()
    }

    /// Pane a narrow window put aside; it comes back when the window is wide again (T23.1).
    private(set) var autoHidden: Pane?
    static let narrowPanes: CGFloat = 620, widePanes: CGFloat = 680

    /// Narrow window → one pane (the active one), wide again → two. Panes the user chose to hide (⌥⌘2) stay as he left them.
    func fitPanes() {
        let w = split.bounds.width
        guard w > 0 else { return }
        if let gone = autoHidden {
            guard w >= Self.widePanes else { return }
            autoHidden = nil
            gone.isHidden = false
            split.adjustSubviews()
            split.setPosition(w * 0.5, ofDividerAt: 0)
            return
        }
        guard let act = active, !left.isHidden, !right.isHidden, w < Self.narrowPanes else { return }
        let gone = otherPane(of: act)
        gone.isHidden = true
        autoHidden = gone
    }

    func tabToOther(from p: Pane) {
        let other = otherPane(of: p)
        // One pane because the window is narrow: Tab shows the other one in its place.
        if autoHidden === other {
            other.isHidden = false
            p.isHidden = true
            autoHidden = p
            split.adjustSubviews()
        }
        other.activate()
    }

    /// One pane or two (⌥⌘2); at launch from the settings.
    func togglePanes() {
        if autoHidden != nil { note("Вікно завузьке для двох панелей — розтягни його ширше"); return }
        right.isHidden.toggle()
        if right.isHidden, active === right { paneActivated(left); left.activate() }
        if !right.isHidden { split.adjustSubviews(); split.setPosition(split.bounds.width * 0.5, ofDividerAt: 0) }
        note(right.isHidden ? "Одна панель — ⌥⌘2 поверне дві" : "Дві панелі")
    }

    // MARK: window

    private func makeWindow() {
        window = MainWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Rustlift"
        // Narrow enough for one pane: below ~620 px for two the inactive pane steps aside (T23.1).
        window.minSize = NSSize(width: 720, height: 520)
        window.backgroundColor = T.bg
        window.toolbarStyle = .unified
        window.setFrameAutosaveName("RustliftMain")
        if window.frame.width < 720 { window.center() }
        window.items = { [weak self] in self?.search.previewURLs() ?? self?.active.previewURLs() ?? [] }
        window.step = { [weak self] e in self?.search.previewURLs() == nil ? self?.active.quickLookStep(e) ?? false : false }
    }

    private func buildContent() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = T.bg.cgColor
        let toolbar = buildToolbar()
        let status = buildStatus()
        // T27: the job status lives in the empty middle of the toolbar (between the view buttons and the search).
        let pill = ActivityPill(text: statusJob, bar: progress)
        activityPill = pill
        pill.onClick = { [weak self] in self?.toggleActivity() }
        pill.onStop = { [weak self] in self?.stopShownJob() }
        toolbar.addSubview(pill)
        let zone = NSLayoutGuide()
        toolbar.addLayoutGuide(zone)
        let pillWidth = pill.widthAnchor.constraint(equalToConstant: 460)
        pillWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            zone.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 290),
            zone.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -490),
            zone.topAnchor.constraint(equalTo: toolbar.topAnchor), zone.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor),
            pill.centerXAnchor.constraint(equalTo: zone.centerXAnchor), pill.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            pill.heightAnchor.constraint(equalToConstant: 34),
            pill.widthAnchor.constraint(lessThanOrEqualTo: zone.widthAnchor), pill.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            pillWidth,
        ])
        sidebar.onOpen = { [weak self] url in self?.active.go(url); self?.active.focusContent() }
        sidebar.onVolumesChanged = { [weak self] vols in
            self?.indexVolumes(vols, force: false); self?.pending.poll(); self?.shelf.refresh(); self?.changes.recount()
            // The status line's «Вільно» follows the disk cassettes.
            if let self, self.active === self.left || self.active === self.right {
                self.statusRight.stringValue = self.statusText(for: self.active).right
            }
        }
        ejector.app = self
        ejector.say = { [weak self] text in self?.note(text) }
        sidebar.onEject = { [weak self] url in
            guard let self, let v = self.sidebar.volumes.first(where: { $0.path == url.path }) else { return }
            self.ejector.eject(v)
        }
        // T33: network folders and saved servers under the disks.
        sidebar.onConnect = { [weak self] in self?.showServers() }
        sidebar.onServer = { [weak self] address in self?.connectSaved(address) }
        sidebar.shareMenu = { [weak self] s in self?.shareMenu(for: s) }
        sidebar.serverMenu = { [weak self] a in self?.serverMenu(for: a) }
        sidebar.cassetteMenu = { [weak self] v in
            guard let self else { return nil }
            return self.ejector.menu(for: v, open: { [weak self] in self?.active.go(URL(fileURLWithPath: v.path)) },
                                     openTab: { [weak self] in self?.active.showInNewTab(URL(fileURLWithPath: v.path)) },
                                     space: { [weak self] in self?.showSpace(uuid: EjectController.key(v)) },
                                     reindex: { [weak self] in self?.indexVolumes([v], force: true); self?.note("Перечитую «\(v.name)»…") },
                                     forget: { [weak self] in
                                         Core.forgetVolume(key: EjectController.key(v))
                                         self?.sidebar.reloadVolumes()
                                         self?.note("«\(v.name)» забуто")
                                     })
        }
        // T26: розвантаження картки — «Розвантажити кліпи…» on the cassette menu, a banner for new cards.
        offload.app = self
        let ejectMenu = sidebar.cassetteMenu
        sidebar.cassetteMenu = { [weak self] v in
            let m = ejectMenu?(v)
            if let m, let items = self?.offload.menuItems(for: v), !items.isEmpty {
                m.insertItem(.separator(), at: 0)
                items.reversed().forEach { m.insertItem($0, at: 0) }
            }
            return m
        }
        let volsChanged = sidebar.onVolumesChanged
        sidebar.onVolumesChanged = { [weak self] vols in volsChanged?(vols); self?.offload.volumesChanged(vols) }
        library.app = self
        library.onChange = { [weak self] in self?.sidebar.refresh(); TabDrag.windows.forEach { $0.side.refresh() } }
        sidebar.library = library
        pending.app = self
        pending.volumes = { [weak self] in self?.sidebar.volumes ?? [] }
        pending.onChange = { [weak self] in self?.sidebar.refresh() }
        pending.onStarted = { [weak self] s in
            self?.track(s.job, s.kind == "move" ? .move : .copy, URL(fileURLWithPath: s.dest))
        }
        sidebar.pending = pending
        sidebar.onDrop = { [weak self] urls, dir, move in self?.transfer(urls, to: dir, kind: move ? .move : .copy) }
        search.onSave = { [weak self] text, plan in self?.library.saveSearch(text, plan: plan) }
        sidebar.onSpace = { [weak self] v in self?.showSpace(uuid: v.uuid.isEmpty ? "name:\(v.name)" : v.uuid) }
        Trash.onChange = { [weak self] in
            self?.sidebar.refresh()
            // The trash view also lists the disks' trashes, which its folder watcher does not see.
            self?.allPanes.filter { Trash.isTrash($0.tab.url) }.forEach { $0.load(keepSelection: true) }
        }
        sidebar.onTool = { [weak self] t in
            switch t {
            case "dupes": self?.showDupes()
            case "forgotten": self?.showOverview(.forgotten)
            case "cache": self?.showOverview(.cache)
            default: self?.showSpace()
            }
        }
        sidebar.shelf = shelf
        shelf.app = self
        shelf.volumes = { [weak self] in self?.sidebar.volumes ?? [] }
        changes.app = self
        jump.volumes = { [weak self] in self?.sidebar.volumes ?? [] }
        palette.volumes = { [weak self] in self?.sidebar.volumes ?? [] }
        palette.say = { [weak self] t in self?.note(t) }
        palette.makeContext = { [weak self] in self?.paletteContext() ?? PaletteContext(acts: [], pane: nil, selection: []) }
        palette.openFolder = { [weak self] url, newTab in
            guard let self else { return }
            if newTab { self.active.newTab() }
            self.active.go(url)
            self.active.focusContent()
        }
        palette.ask = { [weak self] q in
            guard let self else { return }
            self.window.makeKeyAndOrderFront(nil)
            self.search.runSaved(q, plan: nil)
        }
        jump.say = { [weak self] t in self?.note(t) }
        jump.open = { [weak self] url, newTab in
            guard let self else { return }
            if newTab { self.active.newTab() }
            self.active.go(url)
            self.active.focusContent()
        }
        split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        right.isHidden = Prefs.s.look.panes == 1
        split.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: split, queue: .main) { [weak self] _ in
            self?.fitPanes()
        }
        let shelfView = shelf.view
        [toolbar, sidebar, split, shelfView, status, search.panel, jump.panel, palette.panel].forEach(root.addSubview)
        shelfShown = UserDefaults.standard.bool(forKey: "shelfShown") && Prefs.on(.shelf)
        let shelfTop = Prefs.s.ui.shelf == "top"
        shelf.view.onWantsHeight = { [weak self] h in
            guard let self, Prefs.s.ui.shelf == "top", self.shelfShown else { return }
            self.shelfStripHeight = h
            self.shelfWidth.constant = h
        }
        shelfWidth = shelfTop ? shelfView.heightAnchor.constraint(equalToConstant: shelfShown ? shelfStripHeight : 0)
                              : shelfView.widthAnchor.constraint(equalToConstant: shelfShown ? 240 : 0)
        shelfView.isHidden = !shelfShown
        if shelfTop {
            // T19: the shelf as a strip over both panes.
            NSLayoutConstraint.activate([
                shelfView.topAnchor.constraint(equalTo: toolbar.bottomAnchor), shelfView.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
                shelfView.trailingAnchor.constraint(equalTo: root.trailingAnchor), shelfWidth,
                split.topAnchor.constraint(equalTo: shelfView.bottomAnchor), split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                split.topAnchor.constraint(equalTo: toolbar.bottomAnchor), split.trailingAnchor.constraint(equalTo: shelfView.leadingAnchor),
                shelfView.topAnchor.constraint(equalTo: toolbar.bottomAnchor), shelfView.bottomAnchor.constraint(equalTo: status.topAnchor),
                shelfView.trailingAnchor.constraint(equalTo: root.trailingAnchor), shelfWidth,
            ])
        }
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: root.topAnchor), toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor), toolbar.heightAnchor.constraint(equalToConstant: 52),
            sidebar.topAnchor.constraint(equalTo: toolbar.bottomAnchor), sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: status.topAnchor), sidebar.widthAnchor.constraint(equalToConstant: 236),
            split.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor), split.bottomAnchor.constraint(equalTo: status.topAnchor),
            jump.panel.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 40), jump.panel.centerXAnchor.constraint(equalTo: split.centerXAnchor),
            jump.panel.widthAnchor.constraint(equalToConstant: 660), jump.panel.heightAnchor.constraint(equalToConstant: 440),
            palette.panel.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 40), palette.panel.centerXAnchor.constraint(equalTo: split.centerXAnchor),
            palette.panel.widthAnchor.constraint(equalToConstant: 640), palette.panel.heightAnchor.constraint(equalToConstant: 430),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor), status.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor), status.heightAnchor.constraint(equalToConstant: 30),
            left.widthAnchor.constraint(greaterThanOrEqualToConstant: 300), right.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            search.panel.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 6),
            search.panel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            search.panel.widthAnchor.constraint(equalToConstant: 780),
            search.panel.heightAnchor.constraint(equalToConstant: 540),
            search.box.widthAnchor.constraint(equalToConstant: 380), search.box.heightAnchor.constraint(equalToConstant: 30),
        ])
        search.reveal = { [weak self] url in self?.reveal(url) }
        search.notify = { [weak self] text in self?.showInfo("Диск у шухляді", text) }
        search.destination = { [weak self] in self?.active.tab.url ?? FileManager.default.homeDirectoryForCurrentUser }
        search.collect = { [weak self] urls, folder, kind in
            guard let self else { return }
            do {
                let dir = try Core.mkdir(self.active.tab.url.path, folder)
                self.recordMkdir(dir)
                self.active.go(URL(fileURLWithPath: dir))
                self.transfer(urls, to: URL(fileURLWithPath: dir), kind: kind)
            } catch { self.showError(error.localizedDescription) }
        }
        window.contentView = root
        rebuildViewSeg()
        window.toolbar = nil
        window.toolbar = toolbarCtl.toolbar
        toolbarCtl.apply()
        split.layoutSubtreeIfNeeded()
        // T24: two equal halves, the line in the middle.
        if !right.isHidden { split.setPosition(split.bounds.width * 0.5, ofDividerAt: 0) }
    }

    /// The strip under the window toolbar (`NSToolbar` draws the buttons over it; the titlebar is transparent).
    private func buildToolbar() -> NSView {
        let bar = Fill(T.chrome)
        let line = Fill(T.line)
        bar.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: bar.leadingAnchor), line.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bar.bottomAnchor), line.heightAnchor.constraint(equalToConstant: 1),
        ])
        return bar
    }

    private func rebuildViewSeg() {
        viewSegView.orientation = .horizontal
        viewSegView.spacing = 2
        viewSegView.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let mode = active?.tab.mode ?? .list
        viewSegView.addArrangedSubview(toolButton("list.bullet", "Список (⌘1)", on: mode == .list) { [weak self] in self?.setMode(.list) })
        if Prefs.on(.media) {
            viewSegView.addArrangedSubview(toolButton("film", "Медіа: великі мініатюри з прокруткою кадрів (⌘3)", on: mode == .media) { [weak self] in self?.setMode(.media) })
        }
        viewSegView.addArrangedSubview(toolButton("square.grid.2x2", "Плитка (⌘2)", on: mode == .grid) { [weak self] in self?.setMode(.grid) })
    }

    func toolButton(_ icon: String, _ tip: String, on: Bool = false, _ act: @escaping () -> Void) -> Hit {
        let h = Hit()
        h.baseColor = on ? T.hover : .clear
        h.hoverColor = T.hover
        h.radius = 5
        h.springy = true   // T29: hover and press are a short spring
        h.toolTip = tip
        h.onClick = act
        h.setAccessibilityLabel(tip)
        h.setAccessibilityRole(.button)
        let i = symbol(icon, 13, on ? T.fg : T.muted)
        h.addSubview(i)
        NSLayoutConstraint.activate([
            h.widthAnchor.constraint(equalToConstant: 28), h.heightAnchor.constraint(equalToConstant: 26),
            i.centerXAnchor.constraint(equalTo: h.centerXAnchor), i.centerYAnchor.constraint(equalTo: h.centerYAnchor),
        ])
        return h
    }

    private func buildStatus() -> NSView {
        let bar = Fill(T.chrome)
        let line = Fill(T.line)
        [line, statusLeft, statusRight].forEach(bar.addSubview)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: bar.topAnchor), line.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: bar.trailingAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            statusLeft.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14), statusLeft.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            statusRight.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14), statusRight.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    // MARK: PaneHost

    func paneActivated(_ p: Pane) {
        guard active !== p else { return }
        active = p
        left.isActive = p === left
        right.isActive = p === right
        paneChanged(p)
    }


    /// The status bar lines for a pane: selection (size, duration) on the left, free space of its disk on the right.
    func statusText(for p: Pane) -> (left: String, right: String) {
        let sel = p.selectedEntries()
        let total = sel.reduce(UInt64(0)) { $0 + $1.size }
        let clips = sel.compactMap { p.media[$0.path] }.filter { $0.kind == "video" || $0.kind == "audio" }
        let secs = clips.reduce(0) { $0 + $1.duration }
        let durText = secs > 0 ? ", \(Media.duration(secs)) \(clips.count == 1 ? "тривалість" : "сумарно")" : ""
        let left = p.skeletonShown ? "Читаю теку…" : (sel.isEmpty ? "Об'єктів: \(p.entries.count)" : "Обрано \(sel.count) з \(p.entries.count)" + (total > 0 ? ", \(T.size(total))" : "")) + durText
        // exFAT and other non-APFS disks report 0 for "important usage" (same fallback as the disk cassettes).
        // Not asked on a server: the answer may take as long as the server likes, and this runs at every click.
        if Servers.isRemote(p.tab.url.path) { return (left, "") }
        // A fresh URL: the tab's own one keeps the free space it read the first time.
        let rv = try? URL(fileURLWithPath: p.tab.url.path, isDirectory: true).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let important = rv?.volumeAvailableCapacityForImportantUsage ?? 0
        let free: Int64? = important > 0 ? important : rv?.volumeAvailableCapacity.map(Int64.init)
        return (left, free.map { "Вільно \(T.size(UInt64(max($0, 0))))" } ?? "")
    }

    func paneChanged(_ p: Pane) {
        if p === left || p === right || p.window is TornWindow { saveSession() }
        if let w = p.window as? TornWindow {
            // A torn-off window has its own side menu and status bar: the main window's stay as they are.
            w.title = SmartPane.title(p.tab.url) ?? p.tab.url.lastPathComponent
            w.refreshChrome()
            if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().reloadData() }
            return
        }
        guard p === active else { return }
        sidebar.current = p.tab.url
        rebuildViewSeg()
        let st = statusText(for: p)
        statusLeft.stringValue = st.left
        statusRight.stringValue = st.right
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().reloadData() }
    }

    func otherPane(of p: Pane) -> Pane { p === left ? right : left }

    func toggleQuickLook() {
        let panel = QLPreviewPanel.shared()!
        if panel.isVisible { panel.orderOut(nil) } else { panel.makeKeyAndOrderFront(nil) }
    }

    func showError(_ text: String) {
        let a = NSAlert()
        a.messageText = "Не вийшло"
        a.informativeText = text
        a.beginSheetModal(for: window)
    }

    // MARK: index

    /// When a disk that already has a catalog is read anew. The Mac: every 6 hours. A plugged disk: only when the
    /// occupied space differs from what it was at the last scan (2026-12-08: a media disk is filled once a week, and
    /// a full walk at every launch slowed the Mac), and once a week anyway — renames don't change the space.
    /// The working disk changes all the time: there only a big change counts, otherwise every 6 hours.
    enum IndexPolicy {
        static let key = "indexMarks"                   // disk → [occupied bytes, when that scan started]
        static let noise: Int64 = 64 << 20              // macOS's own bookkeeping on exFAT
        /// Disks the user marked «Робочий диск» (right click on a disk): names, none by default.
        static let workKey = "workDisks"
        static var workDisks: Set<String> { Set(UserDefaults.standard.stringArray(forKey: workKey) ?? []) }
        static func setWork(_ name: String, _ on: Bool) {
            var s = workDisks
            if on { s.insert(name) } else { s.remove(name) }
            UserDefaults.standard.set(s.sorted(), forKey: workKey)
        }
        static func stale(removable: Bool, work: Bool = false, age: Int64, scannedAt: Int64, mark: [Int]?, used: Int64) -> Bool {
            if !removable { return age >= 6 * 3600 }
            if age < 600 { return false }
            if age >= (work ? 6 * 3600 : 7 * 86400) { return true }
            // No mark, or the marked scan never finished (the catalog is older than its start).
            guard let mark, mark.count == 2, scannedAt >= Int64(mark[1]) else { return true }
            return abs(used - Int64(mark[0])) > (work ? 1 << 30 : noise)
        }
    }

    func indexVolumes(_ vols: [Volume], force: Bool) {
        let known = Dictionary(Core.indexStatus().map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Int64(Date().timeIntervalSince1970)
        for v in vols where v.online && !v.image {
            let key = v.uuid.isEmpty ? "name:\(v.name)" : v.uuid
            let used = Int64(v.total) - Int64(v.free)
            let marks = UserDefaults.standard.dictionary(forKey: IndexPolicy.key) as? [String: [Int]] ?? [:]
            if !force, let k = known[key], k.files > 0,
               !IndexPolicy.stale(removable: v.removable, work: IndexPolicy.workDisks.contains(v.name), age: now - k.scanned_at, scannedAt: k.scanned_at, mark: marks[key], used: used) { continue }
            if Core.indexScan(uuid: key, name: v.name, roots: roots(for: v)) {
                var m = marks
                m[key] = [Int(used), Int(now)]
                UserDefaults.standard.set(m, forKey: IndexPolicy.key)
            }
        }
        refreshIndexStatus()
    }

    private func roots(for v: Volume) -> [String] {
        guard v.path == "/" else { return [v.path] }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let kids = (try? fm.contentsOfDirectory(atPath: home.path)) ?? []
        // OrbStack mirrors container volumes (even external disks) into the home folder: skip it.
        return kids.filter { !$0.hasPrefix(".") && $0 != "Library" && $0 != "OrbStack" }.map { home.appendingPathComponent($0).path } + ["/Applications"]
    }

    private func refreshIndexStatus() {
        let st = Core.indexStatus()
        sidebar.indexStatus = Dictionary(st.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
        TabDrag.windows.forEach { $0.side.indexStatus = sidebar.indexStatus }
        let scanning = st.contains(where: \.scanning)
        if scanning, indexTimer == nil {
            indexTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refreshIndexStatus() }
        } else if !scanning {
            indexTimer?.invalidate(); indexTimer = nil
        }
    }

    /// Shows a file or folder selected in the active pane and brings the main window forward.
    func reveal(_ url: URL) {
        active.go(url.deletingLastPathComponent())
        active.select(paths: [url.path])
        window.makeKeyAndOrderFront(nil)
        active.focusContent()
    }

    func showSpace(uuid: String? = nil) {
        guard needs(.space) else { return }
        if space == nil { space = SpaceWindow(app: self) }
        space?.show(uuid: uuid)
    }

    private var overviews: [OverviewWindow] = []
    func showOverview(_ m: OverviewWindow.Mode) {
        guard needs(.space) else { return }
        let w = overviews.first { $0.mode == m } ?? { let w = OverviewWindow(app: self, mode: m); overviews.append(w); return w }()
        w.show()
    }

    func showDupes() {
        guard needs(.dupes) else { return }
        if dupes == nil { dupes = DupesWindow(app: self) }
        dupes?.show()
    }

    /// Rustlift → «Перевірити оновлення…»: checks, then offers to install; with an update known, installs at once.
    @MainActor func checkForUpdates() {
        let u = Self.updater
        func offer(_ r: Updater.Release) {
            let a = NSAlert()
            a.messageText = "Є оновлення: Rustlift \(r.version)"
            a.informativeText = "Зараз стоїть \(Updater.current). Rustlift завантажить нову версію, замінить себе й перезапуститься, вкладки лишаться."
            a.addButton(withTitle: "Оновити")
            a.addButton(withTitle: "Пізніше")
            if a.runModal() == .alertFirstButtonReturn { u.install() }
        }
        if let r = u.available { offer(r); return }
        Task { @MainActor in
            await u.check()
            if let r = u.available { offer(r) }
            else if let why = u.checkError { showInfo("Не вдалося перевірити оновлення", "Причина: \(why)") }
            else { showInfo("Остання версія", "Rustlift \(Updater.current) — найновіший.") }
        }
    }

    func showInfo(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.beginSheetModal(for: window)
    }

    // MARK: jobs

    func transfer(_ urls: [URL], to dir: URL, kind: Core.Kind) { startTransfer(urls, to: dir, kind: kind) }

    /// `transfer` that says what happened: the core job (if any) and what went to the «waits for a disk» queue.
    @discardableResult
    func startTransfer(_ urls: [URL], to dir: URL, kind: Core.Kind) -> (job: UInt64?, queued: [URL]) {
        if SmartPane.isSmart(dir) { showError(SmartPane.readOnly); return (nil, []) }
        var srcs = urls.filter { $0.std.deletingLastPathComponent() != dir.std || kind == .copy }
        guard !srcs.isEmpty else { return (nil, []) }
        let all = srcs
        // Anything on an unplugged disk (source or destination) waits in the queue (T9) — if that feature is on.
        if !Prefs.on(.pending) {
            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path) || srcs.contains(where: { !fm.fileExists(atPath: $0.path) }) {
                showError("Диск не підключено. «Чекає диск» вимкнено в Налаштуваннях (⌘,) → Фішки — підключи диск і спробуй ще раз.")
                return (nil, [])
            }
        }
        srcs = pending.split(kind, srcs, to: dir)
        let now = Set(srcs.map(\.path))
        let queued = all.filter { !now.contains($0.path) }
        guard !srcs.isEmpty else { return (nil, queued) }
        do {
            let id = try Core.startJob(kind, srcs.map(\.path), to: dir.path)
            track(id, kind, dir)
            return (id, queued)
        } catch { showError(error.localizedDescription); return (nil, queued) }
    }

    func gather(_ urls: [URL], in parent: URL, name: String) {
        do {
            let (id, dir) = try Gather.start(urls, in: parent, name: name)
            track(id, .move, dir)
        } catch { showError(error.localizedDescription) }
    }

    /// Starts a conversion (T14); the new files get selected in the pane that shows their folder.
    func convert(_ urls: [URL], _ o: ConvOpts) {
        guard let first = urls.first else { return }
        do {
            track(try Core.convert(urls.map(\.path), o), .convert, first.deletingLastPathComponent())
        } catch { showError(error.localizedDescription) }
    }

    /// Shows a running core job in the status bar (progress, result, ⌘Z).
    func track(_ id: UInt64, _ kind: Core.Kind, _ dir: URL) {
        jobs.append((id, kind, dir))
        progress.isHidden = false
        if jobTimer == nil {
            jobTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.pollJobs() }
        }
        pollJobs()
    }

    /// A one-line message in the status bar.
    func say(_ text: String, _ color: NSColor) {
        statusJob.textColor = color
        statusJob.stringValue = text
    }

    private func pollJobs() {
        var remaining: [(id: UInt64, kind: Core.Kind, dest: URL)] = []
        var shown = false
        // The status line shows what is really going: paused and waiting jobs come after, then the queue's order.
        let rank = Dictionary(uniqueKeysWithValues: jobs.map { j -> (UInt64, (Int, Int)) in
            let s = try? Core.status(j.id)
            return (j.id, (s?.paused == true || s?.waiting == true ? 1 : 0, s?.pos ?? 0))
        })
        jobs.sort { rank[$0.id]! < rank[$1.id]! }
        for j in jobs {
            guard let s = try? Core.status(j.id) else { continue }
            if s.finished {
                let pairs = s.pairs.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
                let gathered = Gather.jobs.removeValue(forKey: j.id)
                if let gathered, pairs.isEmpty { Gather.removeIfEmpty(gathered) }
                if !pairs.isEmpty {
                    switch j.kind {
                    case .copy: undoStack.append(.copy(pairs.map(\.1)))
                    case .move: undoStack.append(gathered.map { .gather($0, pairs) } ?? .move(pairs)); shelf.moved(j.id, pairs.map { [$0.0, $0.1] })
                    case .convert, .archive: undoStack.append(.convert(pairs.map(\.1)))
                    }
                }
                let verb = j.kind == .copy ? "Скопійовано" : "Перенесено"
                let arcVerb = Archive.verbs[j.id] ?? "Архів"
                let passwordAsked = j.kind == .archive && s.state == "failed" && Archive.finished(j.id, error: s.error)
                if j.kind == .archive && !passwordAsked { _ = Archive.finished(j.id, error: nil) }
                switch s.state {
                case "failed" where passwordAsked:
                    statusJob.textColor = T.muted
                    statusJob.stringValue = "Потрібен пароль"
                case "done" where j.kind == .archive:
                    statusJob.textColor = T.ok
                    let names = pairs.map { ($0.1 as NSString).lastPathComponent }.joined(separator: ", ")
                    statusJob.stringValue = (arcVerb.hasPrefix("Стискання") ? "Стиснуто: " : "Розпаковано: ") + "\(names). ⌘Z — прибрати"

                case "done" where j.kind == .convert:
                    statusJob.textColor = T.ok
                    statusJob.stringValue = "Перетворено: \(s.done_files) \(Convert.plural(Int(s.done_files))) — поруч з оригіналами. ⌘Z — прибрати"
                case "done" where gathered != nil:
                    statusJob.textColor = T.ok
                    statusJob.stringValue = "У теку «\(j.dest.lastPathComponent)»: \(pairs.count). ⌘Z — повернути"
                case "done":
                    statusJob.textColor = T.ok
                    statusJob.stringValue = "\(verb): \(s.done_files) \(Convert.plural(Int(s.done_files))), \(T.size(s.done_bytes)), розміри збіглися"
                case "cancelled": statusJob.textColor = T.muted; statusJob.stringValue = "Скасовано"
                default:
                    statusJob.textColor = T.bad
                    statusJob.stringValue = "Помилка: \(s.error ?? "")"
                    showError(s.error ?? "")
                }
                if s.state == "done" { logActivity(statusJob.stringValue.replacingOccurrences(of: ". ⌘Z — прибрати", with: "").replacingOccurrences(of: ". ⌘Z — повернути", with: "")) }
                left.load(keepSelection: true)
                right.load(keepSelection: true)
                for p in [left!, right!] where p.tab.url.std == j.dest.std {
                    p.select(paths: Set(pairs.map(\.1)))
                    p.land(Set(pairs.map(\.1)))   // T29: the new rows settle and flash
                }
                // T30: the new folder itself gets selected where it appeared.
                if let gathered, !pairs.isEmpty {
                    for p in [left!, right!] where p.tab.url.std == j.dest.deletingLastPathComponent().std {
                        p.select(paths: [gathered])
                        p.land([gathered])
                    }
                }
            } else {
                remaining.append(j)
                if !shown {
                    shown = true
                    let verb = j.kind == .copy ? "Копіювання" : "Перенесення"
                    statusJob.textColor = T.fg2
                    statusJob.stringValue = j.kind == .archive
                        ? "\(Archive.verbs[j.id] ?? "Архів"): \(Int((s.total_bytes > 0 ? Double(s.done_bytes) / Double(s.total_bytes) : 0) * 100)) % · ⌘. — зупинити"
                        : j.kind == .convert
                        ? "Перетворення: \(s.done_files) з \(s.total_files) \(Convert.plural(Int(s.total_files))) готово · ⌘. — зупинити"
                        : "\(s.paused ? "Пауза · " : "")\(verb) в «\(j.dest.lastPathComponent)»: \(s.done_files) з \(s.total_files), \(T.size(s.done_bytes)) з \(T.size(s.total_bytes))"
                    progress.fraction = s.total_bytes > 0 ? Double(s.done_bytes) / Double(s.total_bytes) : (s.total_files > 0 ? Double(s.done_files) / Double(s.total_files) : 0)
                }
            }
        }
        jobs = remaining
        // Per-file progress of conversions: drawn in the file's row.
        var live: [String: Double] = [:]
        for j in jobs where j.kind == .convert || j.kind == .archive {
            for c in (try? Core.status(j.id))?.current ?? [] { live[c.path] = c.frac }
        }
        if live != Convert.live || !live.isEmpty {
            let changed = Set(live.keys).union(Convert.live.keys)
            Convert.live = live
            left.showLive(changed)
            right.showLive(changed)
        }
        if jobs.isEmpty {
            jobTimer?.invalidate(); jobTimer = nil
            space?.jobsFinished()
        }
        refreshActivity()
    }

    // MARK: activity (T27)

    func logActivity(_ text: String) {
        activityLog.insert(text, at: 0)
        if activityLog.count > 8 { activityLog.removeLast() }
        refreshActivity()
    }

    /// Every running job as a row of the queue popover.
    private func activityItems() -> [ActivityItem] {
        var out: [ActivityItem] = []
        let running = jobs.compactMap { j in (try? Core.status(j.id)).map { (j, $0) } }.filter { !$0.1.finished }
            .sorted { $0.1.pos < $1.1.pos }
        let queued = running.filter { $0.0.kind == .copy || $0.0.kind == .move }.map(\.0.id)
        for (j, s) in running {
            let title: String
            switch j.kind {
            case .copy: title = "Копіювання в «\(j.dest.lastPathComponent)»"
            case .move: title = "Перенесення в «\(j.dest.lastPathComponent)»"
            case .convert: title = "Перетворення"
            case .archive: title = Archive.verbs[j.id] ?? "Архів"
            }
            let frac = s.total_bytes > 0 ? Double(s.done_bytes) / Double(s.total_bytes) : (s.total_files > 0 ? Double(s.done_files) / Double(s.total_files) : 0)
            var detail = "\(s.done_files) з \(s.total_files) \(Convert.plural(Int(s.total_files)))"
            if s.total_bytes > 0 { detail += " · \(T.size(s.done_bytes)) з \(T.size(s.total_bytes))" }
            let cur = s.current?.first.map { ($0.path as NSString).lastPathComponent }
            let id = j.id
            out.append(ActivityItem(title: title, detail: detail, fraction: frac, current: cur, stop: { Core.cancel(id) },
                                    files: j.kind == .copy || j.kind == .move ? id : nil))
            guard let place = queued.firstIndex(of: id) else { continue }
            var item = out.removeLast()
            item.key = "\(id)"
            item.paused = s.paused
            if s.paused { item.detail = "Пауза · " + item.detail } else if s.waiting { item.detail = "У черзі · " + item.detail }
            item.pause = { [weak self] in Core.pause(id, !s.paused); self?.refreshActivity() }
            if place > 0 { item.up = { [weak self] in Core.move(id, up: true); self?.refreshActivity() } }
            if place < queued.count - 1 { item.down = { [weak self] in Core.move(id, up: false); self?.refreshActivity() } }
            out.append(item)
        }
        if Drive.busy {
            out.append(ActivityItem(title: "Google Drive", detail: statusJob.stringValue, fraction: externalProgress, current: nil, stop: { Send.cancelDrive() }))
        }
        return out
    }

    /// How far all running transfers are together (by bytes), for the Dock icon; nil when nothing runs.
    private func overallProgress() -> Double? {
        let running = jobs.compactMap { try? Core.status($0.id) }.filter { !$0.finished }
        guard !running.isEmpty else { return externalProgress }
        let total = running.reduce(0.0) { $0 + Double($1.total_bytes) }
        if total > 0 { return running.reduce(0.0) { $0 + Double($1.done_bytes) } / total }
        let files = running.reduce(0.0) { $0 + Double($1.total_files) }
        return files > 0 ? running.reduce(0.0) { $0 + Double($1.done_files) } / files : 0
    }

    /// The pill follows the status text and the jobs; a message with nothing running fades after 10 s.
    func refreshActivity() {
        DockProgress.show(overallProgress())
        guard activityPill != nil else { return }
        let running = !jobs.isEmpty || Drive.busy
        let text = statusJob.stringValue
        let barOn = !jobs.isEmpty || externalProgress != nil
        progress.isHidden = !barOn
        if jobs.isEmpty, let e = externalProgress { progress.fraction = e }
        // T29: a job that has just finished well (green text) → the pill shows a tick and a soft green flash.
        let finished = wasRunning && !running && !text.isEmpty && statusJob.textColor == T.ok
        wasRunning = running
        activityPill.apply(visible: running || !text.isEmpty, running: running, showBar: barOn, more: max(jobs.count + (Drive.busy ? 1 : 0) - 1, 0), finished: finished)
        activityExpiry?.invalidate()
        activityExpiry = nil
        if !running && !text.isEmpty {
            activityExpiry = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in self?.statusJob.stringValue = "" }
        }
        if activityPanel.isShown { activityPanel.reload(items: activityItems(), recent: activityLog) }
    }

    private func toggleActivity() {
        activityPanel.toggle(from: activityPill, items: activityItems(), recent: activityLog)
    }

    /// The × in the status line stops the job it shows; the ones in the queue stay (⌘. stops everything).
    func stopShownJob() {
        if let j = jobs.first { Core.cancel(j.id) } else if Drive.busy { Send.cancelDrive() }
    }

    @objc func cancelJobs() {
        jobs.forEach { Core.cancel($0.id) }
        if Drive.busy { Send.cancelDrive() }
    }

    // MARK: actions

    func trashSelection() {
        if active.archive != nil { showError(Archive.readOnly); return }
        trash(active.selectedEntries().map(\.url))
    }

    /// Any files to the Trash (panes, the shelf), with ⌘Z and «Повернути назад».
    @discardableResult
    func trash(_ urls: [URL]) -> Int {
        guard !urls.isEmpty else { return 0 }
        var done: [(String, URL)] = []
        for u in urls {
            var out: NSURL?
            do {
                try FileManager.default.trashItem(at: u, resultingItemURL: &out)
                if let out { done.append((u.path, out as URL)) }
            } catch let e as CocoaError where e.code == .fileWriteNoPermission {
                // Owned by root (apps installed by an installer or the App Store): Finder asks for the admin
                // password itself and moves it, exactly as when the user drags it to the Trash there.
                switch Self.finderTrash(u) {
                case .success(let t): done.append((u.path, t))
                case .failure(let msg): if !msg.isEmpty { showError(msg) }; break
                }
            } catch { showError(error.localizedDescription); break }
        }
        if !done.isEmpty {
            undoStack.append(.trash(done))
            Trash.remember(done)
            Trash.refresh()
            sidebar.refresh()
            NSSound(named: "Funk")?.volume = 0
            statusJob.textColor = T.fg2
            statusJob.stringValue = "У Кошику: \(done.count). ⌘Z — повернути"
        }
        allPanes.forEach { $0.load(keepSelection: true) }
        return done.count
    }

    enum FinderTrash { case success(URL), failure(String) }

    /// Moves one item to the Trash through Finder, which asks for the administrator password when needed.
    /// Cancelling the password sheet is a silent failure (empty message).
    static func finderTrash(_ u: URL) -> FinderTrash {
        let path = u.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let src = """
        tell application "Finder"
            set t to delete (POSIX file "\(path)" as alias)
            return POSIX path of (t as alias)
        end tell
        """
        var err: NSDictionary?
        let r = NSAppleScript(source: src)?.executeAndReturnError(&err)
        if let r, let p = r.stringValue { return .success(URL(fileURLWithPath: p)) }
        let code = (err?[NSAppleScript.errorNumber] as? Int) ?? 0
        if code == -128 { return .failure("") } // password sheet cancelled
        if code == -1743 {
            return .failure("Rustlift не має дозволу керувати Finder. Системні параметри → Конфіденційність і безпека → Автоматизація → Rustlift → увімкни Finder.")
        }
        return .failure("Не вдалося перенести «\(u.lastPathComponent)» у Смітник: \((err?[NSAppleScript.errorMessage] as? String) ?? "невідома помилка")")
    }

    func recordRename(from: String, to: String) { undoStack.append(.rename(from, to)) }
    func recordRenames(_ pairs: [[String]]) { if !pairs.isEmpty { undoStack.append(.renames(pairs)) } }
    func recordMkdir(_ p: String) { undoStack.append(.mkdir(p)) }

    @objc func undo() {
        guard let last = undoStack.popLast() else { NSSound.beep(); return }
        let fm = FileManager.default
        do {
            switch last {
            case .copy(let made):
                for p in made { try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil) }
                note("Скасовано копіювання: копії в Кошику")
            case .convert(let made):
                for p in made where fm.fileExists(atPath: p) { try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil) }
                note("Скасовано перетворення: нові файли в Кошику, оригінали на місці")
            case .move(let pairs):
                for (from, to) in pairs { try fm.moveItem(atPath: to, toPath: from) }
                note("Скасовано перенесення")
            case .rename(let old, let new):
                _ = try Core.rename(new, (old as NSString).lastPathComponent)
                note("Скасовано перейменування")
            case .renames(let pairs):
                try Core.renamePairs(pairs.reversed().map { [$0[1], $0[0]] })
                note("Скасовано перейменування: \(pairs.count) — усі назви як були")
            case .mkdir(let p):
                try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil)
                note("Скасовано нову теку")
            case .pasted(let p):
                try fm.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: nil)
                note("Скасовано: текстовий документ у Кошику")
            case .gather(let dir, let pairs):
                try Gather.undo(dir, pairs)
                note("Скасовано: усе повернулось із нової теки")
            case .trash(let items):
                for (orig, inTrash) in items { try fm.moveItem(at: inTrash, to: URL(fileURLWithPath: orig)) }
                note("Повернуто з Кошика: \(items.count)")
            }
        } catch { showError(error.localizedDescription) }
        left.load(keepSelection: true)
        right.load(keepSelection: true)
    }

    func noteStatus(_ s: String) { note(s) }

    // MARK: clipboard

    /// ⌘C: selected text when there is a text selection, otherwise the selected files (search results or the active pane).
    func copyCommand() {
        let key = NSApp.keyWindow
        let inSearchField = !search.panel.isHidden && (key?.firstResponder as? NSTextView) === search.field.currentEditor()
        let searchPick = search.selectedFiles()
        let wantsFiles = inSearchField && (!searchPick.urls.isEmpty || searchPick.offline > 0)
        if !wantsFiles, let t = key?.firstResponder as? NSTextView, t.selectedRange().length > 0 { t.copy(nil); return }
        guard key === window else { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil); return }
        if shelfShown, shelf.view.hasFocus(window.firstResponder) { shelf.view.copyFiles(); return }
        var urls: [URL] = [], offline = 0
        if !search.panel.isHidden {
            (urls, offline) = search.selectedFiles()
        } else {
            urls = active.selectedEntries().map(\.url)
        }
        guard !urls.isEmpty else {
            if offline > 0 { note("Вибрані файли на відключеному диску — підключи його, щоб скопіювати") } else { NSSound.beep() }
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        var t = urls.count == 1 ? "Скопійовано «\(urls[0].lastPathComponent)»" : "Скопійовано \(urls.count) файлів"
        t += " — встав ⌘V у панелі, Finder чи Telegram"
        if offline > 0 { t += " (ще \(offline) на відключеному диску пропущено)" }
        note(t)
    }

    /// ⌘V: text into a text field; files copied earlier into the active pane's folder (copy with size check).
    /// ⌥⌘V (`move`): the same files are moved here instead, as in Finder; ⌘Z brings them back.
    func pasteCommand(move: Bool = false) {
        let key = NSApp.keyWindow
        if key?.firstResponder is NSTextView || key !== window { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil); return }
        let urls = (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else {
            if !move, let text = PasteText.clipboard() { pasteText(text) } else { NSSound.beep() }
            return
        }
        if active.archive != nil { showError(Archive.readOnly); return }
        let dir = active.tab.url
        guard move else { transfer(urls, to: dir, kind: .copy); return }
        if urls.allSatisfy({ $0.std.deletingLastPathComponent() == dir.std }) {
            note("Ці файли вже в цій теці"); NSSound.beep(); return
        }
        let r = startTransfer(urls, to: dir, kind: .move)
        // The old paths are gone after a move: a second ⌘V must not look for them (and queue them as «waits for a disk»).
        if r.job != nil || !r.queued.isEmpty { NSPasteboard.general.clearContents() }
    }

    /// ⌘V with copied text (not files): a new «Текст.txt» in the active folder, its name ready to be typed over.
    private func pasteText(_ text: String) {
        if active.archive != nil { showError(Archive.readOnly); return }
        if SmartPane.isSmart(active.tab.url) { showError(SmartPane.readOnly); return }
        do {
            let file = try PasteText.write(text, into: active.tab.url)
            undoStack.append(.pasted(file.path))
            active.load()
            active.select(paths: [file.path])
            active.renameSelection()
            note("Створено «\(file.lastPathComponent)» зі скопійованого тексту — ⌘Z прибере")
        } catch { showError(error.localizedDescription) }
    }

    func note(_ s: String) { statusJob.textColor = T.fg2; statusJob.stringValue = s }

    /// ⌘E: the disk selected in the active pane (a disk's root folder), otherwise the disk the pane is on.
    func ejectCurrent() {
        guard needs(.eject) else { return }
        let vols = sidebar.volumes.filter { $0.online && $0.path != "/" }
        let sel = active.selectedEntries().map(\.path)
        let here = active.tab.url.std.path
        let pick = vols.first { sel.count == 1 && sel[0] == $0.path }
            ?? vols.filter { here == $0.path || here.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
        // A connected network folder: ⌘E unmounts it, as the eject button does for a disk.
        if pick == nil, let s = sidebar.shares.first(where: { sel.count == 1 && sel[0] == $0.path }) ?? Servers.share(containing: here, in: sidebar.shares) {
            disconnect(s); return
        }
        guard let v = pick else { note("Ця панель не на знімному диску — натисни ⏏ на касеті диска в боковому меню"); NSSound.beep(); return }
        ejector.eject(v)
    }

    /// Palette actions (T17) for disks: «Вийняти KINGSTON» for every plugged-in removable disk.
    func diskActions() -> [Archive.Action] {
        EjectController.actions(volumes: sidebar.volumes) { [weak self] v in self?.ejector.eject(v) }
    }

    func setMode(_ m: ViewMode) { active.setMode(m); rebuildViewSeg(); active.focusContent() }

    // MARK: navigation (T13)

    /// Palette actions (T17) for navigation, «Що змінилось» and the shelf.
    func navActions() -> [Archive.Action] { Nav.actions(app: self) }

    func showChanges(_ range: String = "today") { if needs(.changes) { changes.show(range) } }

    /// ⌘P: the search box goes away so the two never overlap.
    func showJump() {
        search.hide()
        palette.hide()
        window.makeKeyAndOrderFront(nil)
        jump.show()
    }

    /// ⌘K: the action palette (T17); the search box and ⌘P go away so nothing overlaps.
    func showPalette() {
        search.hide()
        jump.hide()
        window.makeKeyAndOrderFront(nil)
        if palette.isShown { palette.hide() } else { palette.show() }
    }

    /// What the palette works on right now: the registry, the active pane's selection, disks, projects.
    func paletteContext() -> PaletteContext {
        let sel = search.panel.isHidden ? active.selectedEntries().map(\.url) : search.selectedFiles().urls
        var c = PaletteContext(acts: Actions.all(self), pane: active, selection: sel)
        c.volumes = sidebar.volumes
        c.disks = diskActions()
        c.servers = serverActions()
        c.projects = library.projects
        c.convert = { [weak self] urls, o in self?.convert(urls, o) }
        c.window = { [weak self] in self?.window }
        c.reindex = { [weak self] v in self?.indexVolumes([v], force: true); self?.note("Перечитую «\(v.name)»…") }
        c.addToProject = { [weak self] folder, id in self?.library.addFolder(folder, toProject: id) }
        c.openProject = { [weak self] p in self?.library.open(p) }
        c.duplicate = { [weak self] urls, dir in self?.transfer(urls, to: dir, kind: .copy) }
        return c
    }

    /// A switched-off feature asked for anyway (a stale shortcut, the palette): say where to switch it on.
    @discardableResult
    func needs(_ f: Feature) -> Bool {
        if Prefs.on(f) { return true }
        note("«\(f.title)» вимкнено — увімкни в Налаштуваннях (⌘,) → Фішки")
        NSSound.beep()
        return false
    }

    func toggleShelf() {
        guard shelfShown || needs(.shelf) else { return }
        shelfShown.toggle()
        UserDefaults.standard.set(shelfShown, forKey: "shelfShown")
        shelf.view.isHidden = !shelfShown
        shelfWidth.constant = shelfShown ? (Prefs.s.ui.shelf == "top" ? shelfStripHeight : 240) : 0
        if shelfShown { shelf.refresh() }
    }

    static let shelfStrip: CGFloat = 150
    /// The strip on top grows with its tiles (T22): 1–4 rows, then it scrolls.
    var shelfStripHeight: CGFloat = 100

    /// The shelf header was dragged and let go: near the top → a strip over the panes, near the right edge → the side.
    func shelfHeadDropped(at p: NSPoint) {
        let r = split.convert(split.bounds, to: nil)
        let top = Prefs.s.ui.shelf == "top"
        if !top, p.y > r.maxY - r.height * 0.3, p.x < r.maxX - 80 {
            Prefs.update("shelf") { $0.ui.shelf = "top" }
        } else if top, p.x > r.maxX - r.width * 0.3, p.y < r.maxY - 40 {
            Prefs.update("shelf") { $0.ui.shelf = "right" }
        }
    }

    /// ⌘B: the chosen search results (unplugged disks too), otherwise the active pane's selection.
    func shelveSelection() {
        guard needs(.shelf) else { return }
        var adds = search.panel.isHidden ? [] : search.shelfAdds()
        if adds.isEmpty { adds = active.selectedEntries().map { ShelfAdd(path: $0.path, size: $0.size, is_dir: $0.is_dir) } }
        guard !adds.isEmpty else { NSSound.beep(); note("Нічого не вибрано — виділи файли в панелі чи в пошуку"); return }
        shelf.add(adds)
    }

}

final class ProgressBar: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    override init(frame: NSRect) { super.init(frame: frame); translatesAutoresizingMaskIntoConstraints = false }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) {
        T.track.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
        T.ok.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: bounds.width * min(max(fraction, 0), 1), height: bounds.height), xRadius: 2, yRadius: 2).fill()
    }
}

// «Безпечно вийняти» (T12): checks before ejecting (core jobs, exFAT names, other volumes, programs with open
// files), the eject itself, then the cassette slides into the drawer and panes on the disk go home.
import AppKit

struct EjectHolder: Decodable {
    let pid: Int32
    let app: String
    let files: [String]
    let dirs: Int
    let cwd: Bool
    let system: Bool
    let own: Bool
    let text: String
    let hint: String
}

struct EjectJob: Decodable { let id: UInt64; let label: String; let frac: Double }
struct EjectSibling: Decodable { let name: String; let mount: String }
struct NfdInfo: Decodable { let count: UInt64; let samples: [String]; let scanned_at: Int64 }

struct EjectCheck: Decodable {
    let name: String
    let mount: String
    let fs: String
    let exfat: Bool
    let image: Bool
    let `internal`: Bool
    let whole: String
    let siblings: [EjectSibling]
    let jobs: [EjectJob]
    let holders: [EjectHolder]
    let nfd: NfdInfo?
    let indexing: Bool
    let nfd_warning: String
}

struct EjectOutcome: Decodable {
    let ok: Bool
    let ejected: [String]
    let error: String
    let dissenters: [EjectHolder]
}

extension Core {
    static func ejectCheck(_ mount: String, key: String, holders: Bool) throws -> EjectCheck {
        try callPublic(rl_eject_check(mount, key, holders), EjectCheck.self)
    }
    static func eject(_ mount: String, key: String, all: Bool, force: Bool) throws -> EjectOutcome {
        try callPublic(rl_eject(mount, key, all, force), EjectOutcome.self)
    }
}

final class EjectController {
    /// The questions the flow can ask; `decide` answers them without a window (selftest).
    enum Question: String { case jobs, nfd, siblings, holders, force }

    weak var app: AppDelegate?
    /// Test hook: answers a question with the index of a button instead of showing a sheet.
    var decide: ((Question, String) -> Int)?
    /// Status line text (the app's status bar; selftest collects it).
    var say: (String) -> Void = { _ in }
    /// Called at the end of every flow: the outcome, or nil when the person stopped it / it could not start.
    var finished: ((EjectOutcome?) -> Void)?
    /// Questions asked in the last flow, in order (selftest reads them).
    private(set) var asked: [Question] = []
    /// What the holders sheet said last (selftest reads it).
    private(set) var lastHolders = ""
    /// Mounts being ejected right now: a second ⏏ on the same disk is ignored.
    private var running: Set<String> = []
    private var waitTimer: Timer?

    private struct Flow {
        let mount: String
        let key: String
        let name: String
        var all = true
        var exfat = false
    }

    static func key(_ v: Volume) -> String { v.uuid.isEmpty ? "name:\(v.name)" : v.uuid }

    /// Palette actions (T17): one «Вийняти KINGSTON» per plugged-in removable disk.
    static func actions(volumes: [Volume], run: @escaping (Volume) -> Void) -> [Archive.Action] {
        volumes.filter { $0.online && $0.removable && $0.path != "/" }.map { v in
            Archive.Action(id: "disk.eject.\(key(v))", title: "Вийняти \(v.name)", key: "⌘E") { run(v) }
        }
    }

    // MARK: flow

    func eject(_ v: Volume) {
        guard v.online, v.path != "/" else { say("«\(v.name)» не підключено"); return }
        guard v.removable else { say("«\(v.name)» — внутрішній диск Мака, його не виймають"); return }
        start(Flow(mount: v.path, key: Self.key(v), name: v.name))
    }

    /// For tests: eject what is mounted at `mount` with this catalog key.
    func eject(mount: String, key: String, name: String) { start(Flow(mount: mount, key: key, name: name)) }

    private func start(_ f: Flow) {
        guard !running.contains(f.mount) else { return }
        running.insert(f.mount)
        asked = []
        say("Перевіряю «\(f.name)» перед вийманням…")
        firstLook(f)
    }

    private func end(_ f: Flow, _ o: EjectOutcome?) {
        running.remove(f.mount)
        finished?(o)
    }

    private func background<T>(_ work: @escaping () throws -> T, _ done: @escaping (Result<T, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try work() }
            DispatchQueue.main.async { done(r) }
        }
    }

    /// Step 1: jobs of the core on this disk (fast, no lsof).
    private func firstLook(_ f: Flow) {
        background({ try Core.ejectCheck(f.mount, key: f.key, holders: false) }) { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let e): self.fail(f, e.localizedDescription)
            case .success(let c):
                var f = f
                f.exfat = c.exfat
                if !c.jobs.isEmpty { self.askJobs(f, c) } else { self.nfdStep(f, c) }
            }
        }
    }

    private func askJobs(_ f: Flow, _ c: EjectCheck) {
        let list = c.jobs.map { j in "\(j.label.prefix(1).uppercased() + j.label.dropFirst()) — \(Int(j.frac * 100)) %" }.joined(separator: "\n")
        ask(.jobs, "На «\(f.name)» ще йде робота", "\(list)\n\nМожу дочекатися й вийняти сам, щойно закінчиться, або зупинити її зараз (зроблене частково лишиться як є).",
            ["Дочекатися й вийняти", "Зупинити й вийняти", "Не виймати"]) { [weak self] i in
            guard let self else { return }
            switch i {
            case 0:
                self.say("Вийму «\(f.name)», щойно закінчиться \(c.jobs.map(\.label).joined(separator: ", "))")
                self.waitJobs(f)
            case 1:
                for j in c.jobs { if j.id == 0 { Core.dupesCancel() } else { Core.cancel(j.id) } }
                self.say("Зупиняю роботу з «\(f.name)»…")
                self.waitJobs(f)
            default: self.stopped(f)
            }
        }
    }

    /// Polls until no core job uses the disk any more, then goes on with the checks.
    private func waitJobs(_ f: Flow) {
        waitTimer?.invalidate()
        waitTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard let c = try? Core.ejectCheck(f.mount, key: f.key, holders: false) else { t.invalidate(); self.fail(f, "«\(f.name)» зник, поки я чекав"); return }
            if c.jobs.isEmpty {
                t.invalidate()
                self.waitTimer = nil
                self.nfdStep(f, c)
            }
        }
    }

    /// Step 2 (exFAT): names in NFD from the catalog.
    private func nfdStep(_ f: Flow, _ c: EjectCheck) {
        guard !c.nfd_warning.isEmpty else { siblingsStep(f, c); return }
        let samples = (c.nfd?.samples ?? []).prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        ask(.nfd, "Назви на «\(f.name)» для Windows", "\(c.nfd_warning)\(samples.isEmpty ? "" : "\nНаприклад: \(samples).")\n\n«Полікувати назви» відкриє перевірку для Windows на всьому диску; вийняти можна після неї.",
            ["Полікувати назви", "Вийняти так", "Не виймати"]) { [weak self] i in
            guard let self else { return }
            switch i {
            case 0:
                self.stopped(f, quiet: true)
                self.fixNames(f)
            case 1: self.siblingsStep(f, c)
            default: self.stopped(f)
            }
        }
    }

    private func fixNames(_ f: Flow) {
        guard let app, let pane = app.active else { return }
        pane.go(URL(fileURLWithPath: f.mount))
        pane.select(paths: [])
        Rename.windowsFix(pane)
    }

    /// Step 3: other volumes on the same physical disk.
    private func siblingsStep(_ f: Flow, _ c: EjectCheck) {
        guard !c.siblings.isEmpty else { holdersStep(f); return }
        let names = c.siblings.map { "«\($0.name)»" }.joined(separator: ", ")
        ask(.siblings, "Вийняти всі томи диска?", "На тому самому диску, що й «\(f.name)», ще \(c.siblings.count == 1 ? "том" : "томи") \(names). Від'єднати диск фізично можна лише тоді, коли вийнято всі.",
            ["Вийняти всі", "Лише «\(f.name)»", "Не виймати"]) { [weak self] i in
            guard let self else { return }
            var f = f
            switch i {
            case 0: f.all = true; self.holdersStep(f)
            case 1: f.all = false; self.holdersStep(f)
            default: self.stopped(f)
            }
        }
    }

    /// Step 4: programs with open files (lsof). macOS services and Rustlift itself do not stop the eject.
    private func holdersStep(_ f: Flow) {
        say("Дивлюся, хто тримає файли на «\(f.name)»…")
        background({ try Core.ejectCheck(f.mount, key: f.key, holders: true) }) { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let e): self.fail(f, e.localizedDescription)
            case .success(let c):
                let blocking = c.holders.filter { !$0.system && !$0.own }
                if blocking.isEmpty { self.doEject(f, force: false) } else { self.askHolders(f, blocking) }
            }
        }
    }

    private func askHolders(_ f: Flow, _ hs: [EjectHolder]) {
        let lines = hs.prefix(6).map { h -> String in
            var s = "• \(h.text)"
            if let first = h.files.first { s += " (\((first as NSString).lastPathComponent)\(h.files.count > 1 ? "…" : ""))" }
            if !h.hint.isEmpty { s += "\n   \(h.hint)" }
            return s
        }
        lastHolders = hs.map(\.text).joined(separator: "; ")
        say("«\(f.name)» зайнятий: \(lastHolders)")
        ask(.holders, "«\(f.name)» ще зайнятий", lines.joined(separator: "\n") + "\n\nЗакрий файли й натисни «Спробувати ще».",
            ["Спробувати ще", "Вийняти примусово…", "Не виймати"]) { [weak self] i in
            guard let self else { return }
            switch i {
            case 0: self.holdersStep(f)
            case 1:
                self.ask(.force, "Вийняти «\(f.name)» примусово?", "\(hs.map(\.app).joined(separator: ", ")) втратять доступ до файлів на диску: незбережене в них може пропасти, а файл, який саме записується, — зіпсуватися.",
                         ["Вийняти примусово", "Не виймати"]) { [weak self] j in
                    if j == 0 { self?.doEject(f, force: true) } else { self?.stopped(f) }
                }
            default: self.stopped(f)
            }
        }
    }

    private func doEject(_ f: Flow, force: Bool) {
        say("Записую все на «\(f.name)» і виймаю…")
        app?.sidebar.hold()
        background({ try Core.eject(f.mount, key: f.key, all: f.all, force: force) }) { [weak self] r in
            guard let self else { return }
            if case .success(let o) = r, o.ok {} else { self.app?.sidebar.release() }
            switch r {
            case .failure(let e): self.fail(f, e.localizedDescription)
            case .success(let o) where o.ok: self.ejected(f, o)
            case .success(let o):
                // Refused: ask lsof again; diskutil's own dissenters fill in what lsof cannot see.
                self.background({ try Core.ejectCheck(f.mount, key: f.key, holders: true) }) { [weak self] r2 in
                    guard let self else { return }
                    var hs = ((try? r2.get())?.holders ?? []).filter { !$0.own }
                    for d in o.dissenters where !hs.contains(where: { $0.pid == d.pid }) { hs.append(d) }
                    if hs.isEmpty {
                        self.fail(f, "macOS не відпустив диск: \(o.error)")
                    } else {
                        self.askHolders(f, hs)
                    }
                }
            }
        }
    }

    private func ejected(_ f: Flow, _ o: EjectOutcome) {
        let names = o.ejected.map { "«\($0)»" }.joined(separator: ", ")
        var text = "\(names) вийнято — можна від'єднати"
        if f.exfat { text += ". exFAT: висмикувати лише після ⏏, інакше може зламатися таблиця файлів" }
        if let app {
            let mounts = [f.mount] + (f.all ? app.sidebar.volumes.filter { o.ejected.contains($0.name) && $0.path != f.mount }.map(\.path) : [])
            var moved: [String] = []
            for (p, side) in [(app.left!, "Ліва"), (app.right!, "Права")] where mounts.contains(where: { p.tab.url.path == $0 || p.tab.url.path.hasPrefix($0 + "/") }) {
                p.go(FileManager.default.homeDirectoryForCurrentUser)
                moved.append(side)
            }
            if !moved.isEmpty {
                text += ". \(moved.joined(separator: " і ")) \(moved.count == 1 ? "панель перейшла" : "панелі перейшли") в Домівку, бо диска більше нема"
            }
            app.sidebar.animateEject(mounts)
        }
        say(text)
        end(f, o)
    }

    private func stopped(_ f: Flow, quiet: Bool = false) {
        if !quiet { say("«\(f.name)» не виймаю") }
        end(f, nil)
    }

    private func fail(_ f: Flow, _ text: String) {
        say("Не вийшло вийняти «\(f.name)»: \(text)")
        if decide == nil { app?.showError(text) }
        end(f, nil)
    }

    // MARK: sheets

    private func ask(_ q: Question, _ title: String, _ text: String, _ buttons: [String], _ answer: @escaping (Int) -> Void) {
        asked.append(q)
        if let decide {
            let i = decide(q, text)
            DispatchQueue.main.async { answer(i) }
            return
        }
        // T29: the forced eject is confirmed by holding a button down; «Не виймати» (Esc) stays.
        if q == .force, buttons.count >= 2 {
            let (a, hb) = HoldConfirm.make(title: title, text: text, hold: buttons[0], cancel: buttons[buttons.count - 1],
                                           others: Array(buttons.dropFirst().dropLast()), style: .critical)
            // The alert's own buttons are buttons[1...], so button i there is answer i + 1; the hold is answer 0.
            HoldConfirm.present(a, hb, in: app?.window) { r in
                if r == HoldConfirm.holdCode { answer(0); return }
                answer(r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 1)
            }
            return
        }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.alertStyle = .warning
        for b in buttons { a.addButton(withTitle: b) }
        // The last button («Не виймати») answers Esc.
        a.buttons.last?.keyEquivalent = "\u{1b}"
        let done: (NSApplication.ModalResponse) -> Void = { r in answer(r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue) }
        if let w = app?.window { a.beginSheetModal(for: w, completionHandler: done) } else { done(a.runModal()) }
    }

    // MARK: menu

    /// Right click on a cassette.
    func menu(for v: Volume, open: @escaping () -> Void, openTab: @escaping () -> Void, space: @escaping () -> Void, reindex: @escaping () -> Void, forget: @escaping () -> Void) -> NSMenu {
        let m = NSMenu()
        if v.online {
            m.addItem(ClosureItem(title: "Відкрити", key: "") { open() })
            m.addItem(ClosureItem(title: "Відкрити в новій вкладці", key: "") { openTab() })
        }
        m.addItem(ClosureItem(title: "Місце на диску", key: "") { space() })
        if v.online { m.addItem(ClosureItem(title: "Оновити індекс", key: "") { reindex() }) }
        if v.removable && v.path != "/" {
            // A working disk changes all day: its catalog is read anew only on a big change or every 6 hours.
            let work = AppDelegate.IndexPolicy.workDisks.contains(v.name)
            let w = ClosureItem(title: "Робочий диск (часто змінюється)", key: "") { AppDelegate.IndexPolicy.setWork(v.name, !work) }
            w.state = work ? .on : .off
            w.toolTip = "Для диска, на якому щодня працюєш: каталог оновлюється при великих змінах або раз на 6 годин, а не щоразу"
            m.addItem(w)
        }
        if v.online && v.removable && v.path != "/" {
            m.addItem(.separator())
            let i = ClosureItem(title: "Вийняти «\(v.name)»", key: "e") { [weak self] in self?.eject(v) }
            i.keyEquivalentModifierMask = [.command]
            m.addItem(i)
        }
        if !v.online {
            m.addItem(.separator())
            m.addItem(ClosureItem(title: "Забути диск…", key: "") {
                if HoldConfirm.ask(title: "Забути «\(v.name)»?",
                                   text: "Диск зникне зі списку, а його файли — з пошуку. Підключиш знову — Rustlift запам'ятає його наново.",
                                   hold: "Забути") { forget() }
            })
        }
        return m
    }
}

/// `--selftest` with `RUSTLIFT_EJECT_SELFTEST=1` (the T12 validator; real disks are refused by the core because it
/// also sets `RUSTLIFT_EJECT_ONLY_IMAGES=1`): three disk images made here, ejected through the window's flow
/// without clicks.
func ejectSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let env = ProcessInfo.processInfo.environment
    guard env["RUSTLIFT_EJECT_SELFTEST"] == "1", env["RUSTLIFT_EJECT_ONLY_IMAGES"] == "1" else { return }
    let fm = FileManager.default
    let dir = URL(fileURLWithPath: env["RUSTLIFT_TEST_DIR"] ?? base.path).appendingPathComponent("rl-eject-self-\(getpid())")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    var devs: [String] = []
    defer {
        for d in devs { run("/usr/bin/hdiutil", ["detach", "-force", "-quiet", d]) }
        try? fm.removeItem(at: dir)
    }
    @discardableResult func run(_ exe: String, _ args: [String]) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
    func image(_ fs: String, _ name: String, _ size: String) -> String? {
        let f = dir.appendingPathComponent(name).path
        run("/usr/bin/hdiutil", ["create", "-quiet", "-size", size, "-type", "SPARSE", "-fs", fs, "-volname", name, f])
        let out = run("/usr/bin/hdiutil", ["attach", "-nobrowse", f + ".sparseimage"])
        if let d = out.split(separator: "\n").first?.split(separator: " ").first { devs.append(String(d)) }
        return fm.fileExists(atPath: "/Volumes/\(name)") ? "/Volumes/\(name)" : nil
    }
    func uuid(_ mount: String) -> String {
        (try? URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString ?? ""
    }
    let tag = getpid() % 10000
    let ec = EjectController()
    var said: [String] = []
    ec.say = { said.append($0) }
    func flow(_ mount: String, _ answers: [EjectController.Question: Int], timeout: TimeInterval = 30) -> EjectOutcome?? {
        var result: EjectOutcome?? = .none
        ec.decide = { q, _ in answers[q] ?? 99 }
        ec.finished = { result = .some($0) }
        ec.eject(mount: mount, key: uuid(mount), name: (mount as NSString).lastPathComponent)
        let until = Date().addingTimeInterval(timeout)
        while result == nil, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return result
    }

    // 1. A free disk with a job waiting for it in the T9 queue: ejects; the queued job stays.
    if let a = image("ExFAT", "RLS\(tag)", "200m") {
        let key = uuid(a)
        let src = base.appendingPathComponent("для-диска.txt")
        fm.createFile(atPath: src.path, contents: Data(repeating: 7, count: 1024))
        _ = Core.pendingOpen(base.appendingPathComponent("pending-eject.json").path)
        let mac = Volume(uuid: "MAC", name: "Mac", path: base.path, total: 0, free: 0, fs: "APFS", removable: false, online: true, last_seen: 0)
        let stickOff = Volume(uuid: key, name: "RLS\(tag)", path: a, total: 0, free: 0, fs: "ExFAT", removable: true, online: false, last_seen: 0)
        let added = try? Core.pendingAdd(.copy, [src.path], to: a, volumes: [mac, stickOff])
        let r = flow(a, [:])
        let after = (try? Core.pendingPoll([mac, stickOff]))?.tasks ?? []
        let ok = r??.ok == true && !fm.fileExists(atPath: a) && ec.asked.isEmpty && added?.task != nil && after.contains { $0.id == added?.task?.id }
        check("безпечне виймання: перевірка й виймання через міст", ok, "\(said.last ?? "—"); у черзі T9: \(after.count)")
        for t in after { Core.pendingCancel(t.id) }
    } else { check("безпечне виймання: перевірка й виймання через міст", false, "образ не змонтувався") }

    // 2. A file held open by `tail -f`: the flow names the program; «Вийняти примусово» → confirmed → ejected.
    if let x = image("ExFAT", "RLH\(tag)", "200m") {
        let file = x + "/журнал.txt"
        fm.createFile(atPath: file, contents: Data("x\n".utf8))
        let tail = Process(); tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail"); tail.arguments = ["-f", file]
        tail.standardOutput = FileHandle.nullDevice; tail.standardError = FileHandle.nullDevice
        try? tail.run()
        defer { tail.terminate(); tail.waitUntilExit() }
        // Wait until lsof really sees the file open (a fixed pause was a flake under load).
        let seen = Date().addingTimeInterval(10)
        while Date() < seen, !((try? Core.ejectCheck(x, key: uuid(x), holders: true))?.holders.contains { $0.pid == tail.processIdentifier && !$0.files.isEmpty } ?? false) {
            usleep(100_000)
        }
        let r = flow(x, [.holders: 1, .force: 0])
        let ok = r??.ok == true && ec.asked == [.holders, .force] && ec.lastHolders.contains("tail тримає 1 файл") && !fm.fileExists(atPath: x)
        check("безпечне виймання: хто тримає і примусово", ok, "\(ec.asked.map(\.rawValue)) · \(ec.lastHolders)")
    } else { check("безпечне виймання: хто тримає і примусово", false, "образ не змонтувався") }

    // 3. A copy onto the disk is running: the flow asks, waits («Дочекатися»), then ejects after the copy is done.
    //    The source is a FIFO, so the copy stays open until the test lets it go — no timing involved.
    if let y = image("ExFAT", "RLW\(tag)", "200m") {
        let fifo = dir.appendingPathComponent("труба").path
        mkfifo(fifo, 0o644)
        let id = try? Core.startJob(.copy, [fifo], to: y)
        var result: EjectOutcome?? = .none
        ec.finished = { result = .some($0) }
        ec.decide = { q, _ in
            guard q == .jobs else { return 99 }
            // «Дочекатися»; a moment later the «copy» gets its end of file and finishes.
            DispatchQueue.global().async {
                let until = Date().addingTimeInterval(20)
                while Date() < until {
                    let fd = open(fifo, O_WRONLY | O_NONBLOCK)
                    if fd >= 0 { close(fd); break }
                    usleep(50_000)
                }
            }
            return 0
        }
        ec.eject(mount: y, key: uuid(y), name: "RLW\(tag)")
        let stop = Date().addingTimeInterval(60)
        while result == nil, Date() < stop { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let copied = id.flatMap { try? Core.status($0) }
        let ok = result??.ok == true && ec.asked == [.jobs] && copied?.state == "done" && said.contains { $0.contains("щойно закінчиться копіювання") }
        check("безпечне виймання: чекає копіювання", ok, "\(ec.asked.map(\.rawValue)), копія \(copied?.state ?? "—")")
    } else { check("безпечне виймання: чекає копіювання", false, "образ не змонтувався") }

    // 4. exFAT with names in NFD (counted by the catalog scan): the flow warns before ejecting; «Вийняти так» ejects.
    if let n = image("ExFAT", "RLN\(tag)", "200m") {
        let key = uuid(n)
        fm.createFile(atPath: n + "/Київ_мо\u{0438}\u{0306}.txt", contents: Data("x".utf8))
        Core.indexScan(uuid: key, name: "RLN\(tag)", roots: [n])
        let until = Date().addingTimeInterval(10)
        while Core.indexStatus().contains(where: { $0.uuid == key && $0.scanning }) || !Core.indexStatus().contains(where: { $0.uuid == key }), Date() < until { usleep(20_000) }
        var warned = ""
        ec.decide = { q, text in if q == .nfd { warned = text }; return q == .nfd ? 1 : 99 }
        var result: EjectOutcome?? = .none
        ec.finished = { result = .some($0) }
        ec.eject(mount: n, key: key, name: "RLN\(tag)")
        let stop = Date().addingTimeInterval(30)
        while result == nil, Date() < stop { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let ok = result??.ok == true && ec.asked == [.nfd] && warned.contains("1 назва") && warned.contains("Київ_мой.txt") && !fm.fileExists(atPath: n)
        check("безпечне виймання: exFAT і назви NFD з каталогу", ok, "\(ec.asked.map(\.rawValue)) · \(warned.split(separator: "\n").first ?? "—")")
    } else { check("безпечне виймання: exFAT і назви NFD з каталогу", false, "образ не змонтувався") }
}

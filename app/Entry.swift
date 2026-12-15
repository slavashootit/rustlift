// Entry point. `Rustlift --selftest` checks the Swift→Rust bridge without opening a window.
import AppKit

func selftest() -> Int32 {
    var failed = 0
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        print("\(ok ? "OK  " : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        if !ok { failed += 1 }
    }
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("rustlift-selftest-\(getpid())")
    try? fm.removeItem(at: base)
    let src = base.appendingPathComponent("Джерело")
    let dst = base.appendingPathComponent("Ціль")
    try? fm.createDirectory(at: src, withIntermediateDirectories: true)
    try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
    fm.createFile(atPath: src.appendingPathComponent("кліп_2.mov").path, contents: Data(repeating: 1, count: 5_000_000))
    fm.createFile(atPath: src.appendingPathComponent("кліп_10.mov").path, contents: Data("x".utf8))
    check("версія ядра", Core.version() != "?", Core.version())
    do {
        let l = try Core.list(src.path, hidden: false)
        check("список теки", l.entries.map(\.name) == ["кліп_2.mov", "кліп_10.mov"], l.entries.map(\.name).joined(separator: ", "))
    } catch { check("список теки", false, error.localizedDescription) }
    do {
        let id = try Core.startJob(.copy, [src.path], to: dst.path)
        var s = try Core.status(id)
        let deadline = Date().addingTimeInterval(20)
        while !s.finished && Date() < deadline { usleep(20_000); s = try Core.status(id) }
        let copied = (try? fm.attributesOfItem(atPath: dst.appendingPathComponent("Джерело/кліп_2.mov").path)[.size] as? Int) ?? 0
        check("копія через завдання", s.state == "done" && copied == 5_000_000, "\(s.state), \(s.done_files) файлів")
    } catch { check("копія через завдання", false, error.localizedDescription) }
    do {
        let p = try Core.mkdir(dst.path, "Нова тека")
        let r = try Core.rename(p, "Монтаж")
        check("нова тека й перейменування", r.hasSuffix("Монтаж") && fm.fileExists(atPath: r))
    } catch { check("нова тека й перейменування", false, error.localizedDescription) }
    let clip = base.appendingPathComponent("тест.mp4").path
    let ff = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { fm.isExecutableFile(atPath: $0) }
    if let ff {
        let pr = Process()
        pr.executableURL = URL(fileURLWithPath: ff)
        pr.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=320x240:rate=30:duration=1", "-pix_fmt", "yuv420p", clip]
        try? pr.run(); pr.waitUntilExit()
        let m = try? Core.probe([clip]).first
        check("відео-дані через ядро", m?.kind == "video" && m?.width == 320 && Media.fps(m!) == "30",
              m.map { "\(Media.duration($0.duration)) \(Media.frame($0)) \(Media.fps($0)) \($0.codec)" } ?? "немає")
    } else { check("відео-дані через ядро", false, "немає ffmpeg") }
    // Search bridge: scan a small tree into a throwaway catalog folder, then search it.
    let tree = base.appendingPathComponent("Диск/Демо 512")
    try? fm.createDirectory(at: tree, withIntermediateDirectories: true)
    fm.createFile(atPath: tree.appendingPathComponent("дрон_склад.mp4").path, contents: Data("x".utf8))
    _ = rl_index_init(base.appendingPathComponent("index").path).map { rl_free($0) }
    Core.indexScan(uuid: "SELFTEST", name: "ТЕСТ", roots: [base.appendingPathComponent("Диск").path])
    let until = Date().addingTimeInterval(10)
    while Core.indexStatus().contains(where: { $0.scanning }) || Core.indexStatus().isEmpty, Date() < until { usleep(20_000) }
    let r = Core.search("512 дрон")
    check("пошук по каталогу", r.total == 1 && r.hits.first?.volume == "ТЕСТ", "\(r.total) за \(String(format: "%.1f", r.millis)) мс")
    if let t = try? Core.spaceTree(uuid: "SELFTEST", path: "") {
        check("місце на диску: дерево через міст", t.files == 1 && t.children.first?.name == "Демо 512" && t.children.first?.kind == "video",
              "\(t.files) файл, \(t.children.first?.name ?? "—")")
    } else { check("місце на диску: дерево через міст", false, "немає відповіді") }
    // Projects bridge: discover one project from a CLAUDE.md, then save and read back.
    let proot = base.appendingPathComponent("Projects/zhk")
    try? fm.createDirectory(at: proot, withIntermediateDirectories: true)
    try? "# ЖК обліт — тест\n`/Volumes/Seagate/PROJECTS/ЖК обліт/!RENDER`".write(to: proot.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
    let pfile = base.appendingPathComponent("projects.json").path
    if var l = try? Core.projectsLoad(file: pfile, root: base.appendingPathComponent("Projects").path) {
        var reg = l.registry
        reg.favorites = [Fav(name: "PROJECTS", path: "/Volumes/KINGSTON/PROJECTS")]
        l = (try? Core.projectsSave(reg, file: pfile)) ?? l
        let back = try? Core.projectsLoad(file: pfile, root: base.appendingPathComponent("Projects").path)
        _ = l
        check("проєкти: улюблені й розумні теки зберігаються", back?.registry.favorites?.first?.path == "/Volumes/KINGSTON/PROJECTS" && back?.registry.smart.map(\.name) == ["Останні рендери"],
              "\(back?.registry.favorites?.map(\.path) ?? []), розумні теки \(back?.registry.smart.map(\.name) ?? [])")
    } else { check("проєкти: улюблені й розумні теки зберігаються", false, "немає відповіді") }
    let fl = ForkLift.favourites()
    check("проєкти: улюблені з ForkLift читаються", !FileManager.default.fileExists(atPath: ForkLift.db.path) || !fl.isEmpty, fl.map(LibraryController.displayName).joined(separator: ", "))
    let claudeLike = #"{"words":["чорнетк"],"kind":"video","date_from":"","date_to":"","min_size_mb":0,"disk":"","action":"show","folder_name":""}"#
    let decoded = try? JSONDecoder().decode(Plan.self, from: Data(claudeLike.utf8))
    check("план від Claude без плашок розбирається", decoded?.words == ["чорнетк"] && decoded?.kind == "video" && decoded?.chips.isEmpty == true)
    let ans = Core.assist("знайди всі дрони з демо 512 за вересень і склади в одну теку для монтажу", limit: 10)
    check("помічник: розбір через міст", ans?.plan.action == "collect_copy" && ans?.plan.words == ["дрон", "демо", "512"] && ans?.plan.folder_name == "Монтаж_дрон_демо_512",
          ans.map { $0.plan.chips.map { $0.joined(separator: ": ") }.joined(separator: " | ") } ?? "немає відповіді")
    // Project filter (T8): a registry with one project over the scanned test tree, then «#дем» through the bridge.
    let pf2 = base.appendingPathComponent("projects-t8.json").path
    var r8 = ProjectRegistry()
    r8.projects = [Project(id: "t8", name: "Демо", folders: [tree.path])]
    _ = try? Core.projectsSave(r8, file: pf2)
    Core.projectsSource(file: pf2, root: base.appendingPathComponent("нема").path)
    let hint = Core.projectsSuggest("#дем").first?.name
    let a8 = Core.assist("#дем", limit: 10)
    let none8 = Core.assist("#нематакого", limit: 10)
    let back8 = a8.flatMap { try? JSONDecoder().decode(Plan.self, from: JSONEncoder().encode($0.plan)) }
    check("проєкт: фільтр через міст", hint == "Демо" && a8?.plan.projects == ["Демо"] && a8?.results.total == 1
          && a8?.plan.chips.contains(["Проєкт", "Демо"]) == true && none8?.results.total == 0 && back8?.projects == ["Демо"],
          "підказка \(hint ?? "—"), знайдено \(a8?.results.total ?? -1), невідомий \(none8?.results.total ?? -1)")
    dupesSelftest(base: base, check: check)
    pendingSelftest(base: base, check: check)
    convertSelftest(base: base, check: check)
    pasteTextSelftest(base: base, check: check)
    archiveSelftest(base: base, check: check)
    renameSelftest(base: base, check: check)
    ejectSelftest(base: base, check: check)
    navSelftest(base: base, check: check)
    settingsSelftest(base: base, check: check)
    paletteSelftest(base: base, check: check)
    polishSelftest(base: base, check: check)
    t18Selftest(base: base, check: check)
    t19Selftest(base: base, check: check)
    t20Selftest(base: base, check: check)
    t21Selftest(base: base, check: check)
    t22Selftest(base: base, check: check)
    t24Selftest(base: base, check: check)
    t23Selftest(base: base, check: check)
    t29Selftest(base: base, check: check)
    gatherSelftest(base: base, check: check)
    fileListSelftest(base: base, check: check)
    t33Selftest(base: base, check: check)
    try? fm.removeItem(at: base)
    print(failed == 0 ? "selftest: усе гаразд" : "selftest: помилок \(failed)")
    return failed == 0 ? 0 : 1
}

/// App icon: a graphite cassette with an amber fill bar and two reels.
func drawIcon(to path: String) {
    let s: CGFloat = 1024
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    let body = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSColor(hex: 0x16171a).setFill(); body.fill()
    let tape = NSBezierPath(roundedRect: NSRect(x: 200, y: 360, width: 624, height: 330), xRadius: 40, yRadius: 40)
    NSColor(hex: 0x24252a).setFill(); tape.fill()
    for x: CGFloat in [360, 664] {
        let reel = NSBezierPath(ovalIn: NSRect(x: x - 85, y: 440, width: 170, height: 170))
        NSColor(hex: 0x0c0d0e).setFill(); reel.fill()
        let hub = NSBezierPath(ovalIn: NSRect(x: x - 34, y: 491, width: 68, height: 68))
        NSColor(hex: 0xecebe6).setFill(); hub.fill()
    }
    NSColor(hex: 0x2a2b2f).setFill(); NSBezierPath(roundedRect: NSRect(x: 200, y: 230, width: 624, height: 40), xRadius: 20, yRadius: 20).fill()
    NSColor(hex: 0xf4b43c).setFill(); NSBezierPath(roundedRect: NSRect(x: 200, y: 230, width: 430, height: 40), xRadius: 20, yRadius: 20).fill()
    img.unlockFocus()
    guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: path))
}

/// `Rustlift --brain "запит"`: the same path as ⇧↵ in the window — Claude's plan, decoded, then run on the catalogs.
func brainCheck(_ text: String) -> Int32 {
    Core.indexInit()
    var result: Result<Plan, Error>?
    Brain.plan(text, disks: Core.indexStatus().map(\.name).filter { !$0.isEmpty }) { result = $0 }
    let until = Date().addingTimeInterval(90)
    while result == nil, Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    switch result {
    case .success(let p)?:
        guard let a = try? Core.runPlan(p, limit: 3) else { print("FAIL план не виконано"); return 1 }
        print("OK   Claude: " + a.plan.chips.map { $0.joined(separator: ": ") }.joined(separator: " · ") + " → знайдено \(a.results.total)")
        a.results.hits.forEach { print("     \($0.path)") }
        return 0
    case .failure(let e)?: print("FAIL Claude: \(e.localizedDescription)"); return 1
    case nil: print("FAIL Claude не відповів за 90 с"); return 1
    }
}

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { exit(selftest()) }
        if let i = CommandLine.arguments.firstIndex(of: "--offload-selftest"), CommandLine.arguments.count > i + 3 {  // T26
            let a = CommandLine.arguments
            exit(offloadSelftest(card: a[i + 1], dest: a[i + 2], snaps: a[i + 3]))
        }
        if CommandLine.arguments.contains("--import-forklift") {
            Core.indexInit()
            if let n = ForkLift.importInto() { print("OK   улюблені з ForkLift: додано \(n)"); exit(0) }
            print("FAIL улюблені ForkLift не прочитано"); exit(1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--brain"), CommandLine.arguments.count > i + 1 {
            exit(brainCheck(CommandLine.arguments[i + 1]))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), CommandLine.arguments.count > i + 1 {
            settingsSnapshot(prefix: CommandLine.arguments[i + 1])
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-palette"), CommandLine.arguments.count > i + 1 {
            paletteSnapshot(to: CommandLine.arguments[i + 1] + "-empty.png")
            paletteSnapshot(to: CommandLine.arguments[i + 1] + "-query.png", query: "jpg")
            paletteSnapshot(to: CommandLine.arguments[i + 1] + "-ask.png", query: "фінали альфатеха")
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-search"), CommandLine.arguments.count > i + 1 {
            searchSnapshot(prefix: CommandLine.arguments[i + 1])
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-t18"), CommandLine.arguments.count > i + 1 {
            t18Snapshot(prefix: CommandLine.arguments[i + 1])
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-nav"), CommandLine.arguments.count > i + 1 {
            navSnapshot(prefix: CommandLine.arguments[i + 1])
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-rename"), CommandLine.arguments.count > i + 1 {
            renameSnapshot(to: CommandLine.arguments[i + 1])
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-info"), CommandLine.arguments.count > i + 2 {
            infoSnapshot(to: CommandLine.arguments[i + 1], paths: Array(CommandLine.arguments[(i + 2)...]))
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-hold"), CommandLine.arguments.count > i + 1 {
            holdSnapshot(prefix: CommandLine.arguments[i + 1])
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--server-mount-check"), CommandLine.arguments.count > i + 1 {  // T33
            exit(serverMountCheck(CommandLine.arguments[i + 1]))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--server-sniff"), CommandLine.arguments.count > i + 1 {  // T33
            exit(serverSniffCheck(CommandLine.arguments[i + 1]))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-t33"), CommandLine.arguments.count > i + 1 {
            t33Snapshot(prefix: CommandLine.arguments[i + 1])
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--icon"), CommandLine.arguments.count > i + 1 {
            drawIcon(to: CommandLine.arguments[i + 1])
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

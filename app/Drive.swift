// T21 «Відправити ▸»: Google Drive через rclone (те, що вмів віджет «На Диск», тепер тут) і Telegram Desktop.
// Drive: улюблені теки Drive + «Остання» + «Вибрати теку…» (оглядач з «Новою текою»); після вивантаження
// посилання — у буфері. Перевхід у Google — ⌘, → Акаунти. Пастки, перенесені з віджета:
// - Foundation `Process` перекодовує аргументи в NFD, а Drive порівнює назви побайтово → не-ASCII аргументи йдуть
//   printf-екрануванням через `sh -c exec` (`launchSpec`);
// - rclone 1.75 друкує `Redirect URL is set to "http://127.0.0.1:53682/"` перед справжнім посиланням входу, обидва
//   можуть прийти одним шматком stderr → беремо лише слово з `/auth?state=`;
// - після входу rclone питає «Shared Drive?» → stdin `y\ny\nn\n`;
// - Chrome інколи «ковтає» URL від `open` → запускаємо бінарник Chrome з `--profile-directory` основного профілю.
import AppKit
import UserNotifications

struct DriveState: Codable, Equatable {
    var remote = "gdrive:"
    /// Where «Вибрати теку…» opens first.
    var start = ""
    var favorites: [String] = []
    var last: String?
}

enum Drive {
    static var file = Core.support.appendingPathComponent("drive.json")
    /// Tests point rclone at a throwaway config (RCLONE_CONFIG) with a local «drive».
    static var extraEnv: [String: String] = [:]
    /// Tests replace `rclone link` (a local remote has no share links).
    static var linkMaker: ((String) async -> String?)?
    static let rcloneCandidates = ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/usr/bin/rclone"]
    static var rclone: String? { rcloneCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } }
    static let uploadFlags = ["--use-json-log", "--stats", "1s", "--stats-log-level", "NOTICE", "--drive-chunk-size", "64M",
                              "--transfers", "4", "--retries", "5", "--low-level-retries", "20", "--timeout", "60s"]
    static let retryDelays: [Double] = [5, 20, 60]

    private(set) static var state = DriveState()
    private static var loaded = false

    static func load() {
        guard !loaded else { return }
        loaded = true
        if let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(DriveState.self, from: d) { state = s }
    }
    static func reload() { loaded = false; state = DriveState(); load() }
    static func save(_ change: (inout DriveState) -> Void) {
        load()
        change(&state)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: file, options: .atomic)
    }
    static func toggleFavorite(_ path: String) {
        save { s in if let i = s.favorites.firstIndex(of: path) { s.favorites.remove(at: i) } else { s.favorites.append(path) } }
    }
    static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "Мій диск" }

    // MARK: rclone

    struct Result { let status: Int32; let out: String; let errors: [String] }

    /// Non-ASCII arguments travel as printf escapes, so Foundation can't turn «й» into «и» + breve (NFD).
    static func launchSpec(_ bin: String, _ args: [String]) -> (exe: String, args: [String]) {
        guard args.contains(where: { !$0.allSatisfy(\.isASCII) }) else { return (bin, args) }
        func word(_ s: String) -> String {
            if s.allSatisfy(\.isASCII) { return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            return "\"$(printf '" + s.utf8.map { String(format: "\\%03o", $0) }.joined() + "')\""
        }
        return ("/bin/sh", ["-c", "exec " + ([bin] + args).map(word).joined(separator: " ")])
    }

    final class Box: @unchecked Sendable { let lock = NSLock(); var out = Data(); var err = Data(); var errors: [String] = [] }
    /// The running upload, so «Скасувати» can stop it.
    static var current: Process?

    static func run(_ args: [String], stdin: String? = nil, env: [String: String] = [:], track: Bool = false,
                    onLine: ((String, [String: Any]?) -> Void)? = nil) async -> Result {
        guard let bin = rclone else { return Result(status: -1, out: "", errors: ["rclone не знайдено. Постав його в Налаштуваннях (⌘,) → Додатково"]) }
        let p = Process()
        let l = launchSpec(bin, args)
        p.executableURL = URL(fileURLWithPath: l.exe)
        p.arguments = l.args
        p.environment = ProcessInfo.processInfo.environment.merging(extraEnv.merging(env) { $1 }) { $1 }
        let o = Pipe(), e = Pipe()
        p.standardOutput = o; p.standardError = e
        let inPipe = stdin.map { _ in Pipe() }
        if let inPipe { p.standardInput = inPipe }
        let b = Box()
        o.fileHandleForReading.readabilityHandler = { h in let d = h.availableData; b.lock.lock(); b.out.append(d); b.lock.unlock() }
        e.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            b.lock.lock()
            b.err.append(d)
            var lines: [Data] = []
            while let nl = b.err.firstIndex(of: 0x0A) { lines.append(b.err[b.err.startIndex..<nl]); b.err.removeSubrange(b.err.startIndex...nl) }
            b.lock.unlock()
            for line in lines {
                let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
                let text = String(data: line, encoding: .utf8) ?? ""
                if let obj {
                    if (obj["level"] as? String) == "error", let m = obj["msg"] as? String { b.lock.lock(); b.errors.append(m); b.lock.unlock() }
                } else if !text.isEmpty {
                    b.lock.lock(); b.errors.append(text); b.lock.unlock()
                }
                onLine?(text, obj)
            }
        }
        return await withCheckedContinuation { cont in
            p.terminationHandler = { proc in
                o.fileHandleForReading.readabilityHandler = nil
                e.fileHandleForReading.readabilityHandler = nil
                let rest = o.fileHandleForReading.readDataToEndOfFile()
                b.lock.lock(); b.out.append(rest)
                let r = Result(status: proc.terminationStatus, out: String(data: b.out, encoding: .utf8) ?? "", errors: b.errors)
                b.lock.unlock()
                cont.resume(returning: r)
            }
            do {
                try p.run()
                if track { DispatchQueue.main.async { current = p } }
                if let stdin, let inPipe { inPipe.fileHandleForWriting.write(Data(stdin.utf8)); inPipe.fileHandleForWriting.closeFile() }
            } catch { cont.resume(returning: Result(status: -1, out: "", errors: [error.localizedDescription])) }
        }
    }

    static func remotePath(_ path: String) -> String { state.remote + path }

    /// Folders inside `path` ("" = the top of Drive); nil + why when it failed.
    static func folders(in path: String) async -> (list: [String]?, error: String?, auth: Bool) {
        let r = await run(["lsf", remotePath(path), "--dirs-only"])
        guard r.status == 0 else { return (nil, human(r.errors), isAuth(r.errors)) }
        let list = r.out.split(separator: "\n").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }.filter { !$0.isEmpty }
        return (list.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, nil, false)
    }

    static func mkdir(_ name: String, in path: String) async -> String? {
        let full = path.isEmpty ? name : path + "/" + name
        let r = await run(["mkdir", remotePath(full)])
        return r.status == 0 ? nil : human(r.errors)
    }

    static func names(in path: String) async -> Set<String> {
        let r = await run(["lsf", remotePath(path), "--max-depth", "1"])
        guard r.status == 0 else { return [] }
        return Set(r.out.split(separator: "\n").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
    }

    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let c = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            if !taken.contains(c) { return c }
            n += 1
        }
    }

    /// rclone's drive.google.com/open?id=… → the canonical form (previews better in Telegram).
    static func prettyLink(_ raw: String, isDir: Bool) -> String {
        guard let id = URLComponents(string: raw)?.queryItems?.first(where: { $0.name == "id" })?.value else { return raw }
        return isDir ? "https://drive.google.com/drive/folders/\(id)?usp=sharing" : "https://drive.google.com/file/d/\(id)/view?usp=sharing"
    }

    static func link(_ target: String, isDir: Bool) async -> String? {
        if let linkMaker { return await linkMaker(target) }
        let r = await run(["link", remotePath(target)])
        let l = r.out.split(separator: "\n").first.map(String.init) ?? ""
        return r.status == 0 && l.hasPrefix("http") ? prettyLink(l, isDir: isDir) : nil
    }

    static func isAuth(_ errors: [String]) -> Bool {
        let a = errors.joined(separator: "\n").lowercased()
        return a.contains("invalid_grant") || a.contains("oauth2") || a.contains("couldn't fetch token") || a.contains("didn't find section in config file")
    }
    static func isTransient(_ errors: [String]) -> Bool {
        let a = errors.joined(separator: "\n").lowercased()
        return ["ratelimitexceeded", "requests per minute", "no such host", "network is unreachable", "dial tcp", "timeout", "connection reset", "eof"].contains { a.contains($0) }
    }
    static func human(_ errors: [String]) -> String {
        let a = errors.joined(separator: "\n").lowercased()
        if a.contains("didn't find section in config file") { return "Google Drive ще не підключено: ⌘, → Акаунти → «Підключити Google Drive»." }
        if isAuth(errors) { return "Доступ до Google Drive злетів (буває раз на тиждень). ⌘, → Акаунти → «Переввійти»." }
        if a.contains("no such host") || a.contains("network is unreachable") || a.contains("dial tcp") { return "Немає зʼєднання з Google. Перевір інтернет." }
        if a.contains("storagequotaexceeded") || a.contains("uploadlimitexceeded") { return "На Drive закінчилось місце або вичерпано денний ліміт вивантаження." }
        if a.contains("ratelimitexceeded") { return "Google тимчасово обмежує запити — спробуй за хвилину." }
        return errors.last ?? "Невідома помилка rclone."
    }

    // MARK: upload

    struct Progress { var index = 0; var count = 0; var name = ""; var bytes: Int64 = 0; var total: Int64 = 0; var speed: Double = 0 }
    static var busy = false
    static var cancelled = false

    static func size(_ u: URL) -> Int64 {
        var d: ObjCBool = false
        guard FileManager.default.fileExists(atPath: u.path, isDirectory: &d) else { return 0 }
        if !d.boolValue { return Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        var sum: Int64 = 0
        for case let f as URL in FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey]) ?? FileManager.DirectoryEnumerator() {
            sum += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return sum
    }

    /// Several items → ONE link to the folder, but never to a top-level client folder (would share all of it).
    static func sharesFolder(_ folder: String, items: Int) -> Bool {
        let depth = folder.split(separator: "/").count
        return items > 1 && depth >= (folder.hasPrefix("!PROJECTS") ? 3 : 2)
    }

    /// Uploads into `folder` (path on Drive); each item keeps its name (or «(2)» when taken). Returns links or an error.
    static func upload(_ urls: [URL], to folder: String, progress: @escaping (Progress) -> Void) async -> (links: [(String, String)], error: String?, auth: Bool) {
        busy = true; cancelled = false
        defer { busy = false; DispatchQueue.main.async { current = nil } }
        var taken = await names(in: folder)
        var p = Progress(count: urls.count, total: urls.reduce(0) { $0 + size($1) })
        var done: Int64 = 0
        var links: [(String, String)] = []
        let shareFolder = sharesFolder(folder, items: urls.count)
        for (i, u) in urls.enumerated() {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { return (links, "Файл не знайдено: \(u.lastPathComponent)", false) }
            let n = uniqueName(u.lastPathComponent, taken: taken)
            taken.insert(n)
            p.index = i + 1; p.name = n
            progress(p)
            let target = folder.isEmpty ? n : folder + "/" + n
            var attempt = 0
            while true {
                let base = done
                let r = await run([isDir.boolValue ? "copy" : "copyto", u.path, remotePath(target)] + uploadFlags, track: true) { _, obj in
                    guard let s = obj?["stats"] as? [String: Any] else { return }
                    var q = p
                    q.bytes = base + ((s["bytes"] as? NSNumber)?.int64Value ?? 0)
                    q.speed = (s["speed"] as? NSNumber)?.doubleValue ?? 0
                    progress(q)
                }
                if cancelled { return (links, "Скасовано", false) }
                if r.status == 0 { break }
                if isTransient(r.errors), attempt < retryDelays.count {
                    try? await Task.sleep(nanoseconds: UInt64(retryDelays[attempt] * 1e9)); attempt += 1; continue
                }
                return (links, human(r.errors), isAuth(r.errors))
            }
            done += size(u)
            p.bytes = done
            progress(p)
            if !shareFolder {
                guard let l = await link(target, isDir: isDir.boolValue) else { return (links, "Файл на Drive, але посилання не створилось.", false) }
                links.append((n, l))
            }
        }
        if shareFolder {
            guard let l = await link(folder, isDir: true) else { return (links, "Файли на Drive, але посилання на теку не створилось.", false) }
            links.append((name(folder), l))
        }
        save { $0.last = folder }
        return (links, nil, false)
    }

    // MARK: sign in

    static var signingIn = false

    /// `rclone config reconnect` (or `create` when there is no «gdrive» yet); the sign-in page opens in Chrome's main
    /// profile. Only the user signs in — Rustlift never types anything into Google.
    static func signIn(done: @escaping (Bool, String) -> Void) {
        guard !signingIn else { return }
        signingIn = true
        Task {
            let exists = (await run(["listremotes"])).out.split(separator: "\n").contains { String($0) == state.remote }
            let name = String(state.remote.dropLast())
            let args = exists ? ["config", "reconnect", state.remote] : ["config", "create", name, "drive", "scope=drive"]
            var opened = false
            let r = await run(args, stdin: "y\ny\nn\n", env: noBrowserEnv()) { text, _ in
                let link = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" })
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`.,")) }
                    .first { $0.hasPrefix("http://127.0.0.1:") && $0.contains("/auth?state=") }
                guard let link, let url = URL(string: link), !opened else { return }
                opened = true
                DispatchQueue.main.async { openAuthPage(url) }
            }
            DispatchQueue.main.async {
                signingIn = false
                done(r.status == 0, r.status == 0 ? "Google Drive підключено" : human(r.errors))
            }
        }
    }

    static func noBrowserEnv() -> [String: String] {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("rustlift-nobrowser")
        let stub = (dir as NSString).appendingPathComponent("open")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: stub) {
            FileManager.default.createFile(atPath: stub, contents: Data("#!/bin/sh\nexit 0\n".utf8), attributes: [.posixPermissions: 0o755])
        }
        return ["PATH": dir + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")]
    }

    static func openAuthPage(_ url: URL) {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://google.com")!),
              Bundle(url: app)?.bundleIdentifier == "com.google.Chrome", let exe = Bundle(url: app)?.executableURL else {
            NSWorkspace.shared.open(url); return
        }
        var profile = "Default"
        let ls = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
        if let d = try? Data(contentsOf: ls), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let p = j["profile"] as? [String: Any], let last = p["last_used"] as? String, !last.isEmpty { profile = last }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--profile-directory=" + profile, url.absoluteString]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        if (try? p.run()) == nil { NSWorkspace.shared.open(url) }
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first?.activate(options: [])
    }

    /// Is «gdrive:» there and alive? (a quick listing of the top).
    static func check() async -> (ok: Bool, text: String) {
        guard rclone != nil else { return (false, "rclone не знайдено. Постав його в Налаштуваннях (⌘,) → Додатково") }
        let r = await run(["lsf", state.remote, "--dirs-only", "--max-depth", "1"])
        return r.status == 0 ? (true, "Підключено (\(state.remote)), тек угорі: \(r.out.split(separator: "\n").count)") : (false, human(r.errors))
    }
}

// MARK: - sending (menu, palette)

enum Send {
    static let telegramID = "com.tdesktop.Telegram"
    static let telegramMacID = "ru.keepcoder.Telegram"
    /// Tests catch the launch instead of opening Telegram.
    static var openWith: (([URL], URL) -> Void)?

    static var telegramApp: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: telegramID) ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: telegramMacID)
    }

    /// Hands the files to Telegram: it shows its own «Вибрати чат». Nothing is sent until the user picks a chat.
    static func telegram(_ urls: [URL]) {
        let files = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        guard let app = telegramApp else { (NSApp.delegate as? AppDelegate)?.showError("Telegram не знайдено в «Програмах»"); return }
        if let openWith { openWith(files, app); return }
        let c = NSWorkspace.OpenConfiguration()
        c.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: c) { _, err in
            if let err { DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.showError(err.localizedDescription) } }
        }
        (NSApp.delegate as? AppDelegate)?.note("Telegram: вибери чат — \(files.count == 1 ? "«\(files[0].lastPathComponent)»" : "\(files.count) файлів")")
    }

    /// Upload with progress in the status bar; links into the clipboard; a notice at the end.
    static func drive(_ urls: [URL], to folder: String) {
        let app = NSApp.delegate as? AppDelegate
        guard !urls.isEmpty else { return }
        guard !Drive.busy else { app?.note("Drive: зачекай, ще йде попереднє вивантаження"); NSSound.beep(); return }
        app?.note("Drive → \(Drive.name(folder)): починаю…")
        Task {
            let r = await Drive.upload(urls, to: folder) { p in
                let pct = p.total > 0 ? Int(Double(p.bytes) / Double(p.total) * 100) : 0
                let sp = p.speed > 0 ? " · \(T.size(UInt64(p.speed)))/с" : ""
                DispatchQueue.main.async {
                    app?.externalProgress = p.total > 0 ? Double(p.bytes) / Double(p.total) : nil
                    app?.note("Drive → \(Drive.name(folder)): \(p.index)/\(p.count) «\(p.name)» · \(pct) %\(sp). ⌘. — зупинити")
                }
            }
            DispatchQueue.main.async {
                app?.externalProgress = nil
                if !r.links.isEmpty {
                    let text = r.links.count == 1 ? r.links[0].1 : r.links.map { "\($0.0)\n\($0.1)" }.joined(separator: "\n\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                if let e = r.error {
                    app?.note("Drive: \(e)")
                    if e != "Скасовано" { app?.showError(e + (r.auth ? "" : "\n\nСпробуй ще раз з правого кліку → Відправити.")) }
                    if r.auth { app?.showSettings(tab: "accounts") }
                } else {
                    let what = r.links.count == 1 ? "Посилання скопійовано" : "Скопійовано посилань: \(r.links.count)"
                    app?.note("Drive → \(Drive.name(folder)): готово. \(what)")
                    app?.logActivity("Drive → \(Drive.name(folder)): готово. \(what)")
                    NSSound(named: "Glass")?.play()
                    let c = UNMutableNotificationContent()
                    c.title = "Google Drive: \(what.lowercased())"
                    c.body = r.links.map(\.0).joined(separator: ", ")
                    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
                }
            }
        }
    }

    static func cancelDrive() { Drive.cancelled = true; Drive.current?.terminate() }

    /// «Відправити ▸»: Telegram first (the most used), then one «Google Drive…» that opens the folder picker.
    static func menuItem(for urls: [URL], window: NSWindow?) -> NSMenuItem? {
        guard !urls.isEmpty else { return nil }
        Drive.load()
        let sub = NSMenu()
        let tg = ClosureItem(title: "Telegram…", key: "") { telegram(urls) }
        tg.image = NSImage(systemSymbolName: "paperplane", accessibilityDescription: nil)
        tg.toolTip = "Відкриє Telegram з цими файлами — сам обираєш чат"
        tg.isEnabled = telegramApp != nil
        sub.addItem(tg)
        sub.addItem(.separator())
        // One Drive item (the user, 2026-12-05): the picker remembers the last folder and the favourites itself.
        let pick = ClosureItem(title: "Google Drive…", key: "") { DrivePicker.show(for: urls) }
        pick.image = NSImage(systemSymbolName: "icloud.and.arrow.up", accessibilityDescription: nil)
        pick.toolTip = "Вибрати теку на Drive і вивантажити"
        sub.addItem(pick)
        let item = NSMenuItem(title: "Відправити", action: nil, keyEquivalent: "")
        item.identifier = NSUserInterfaceItemIdentifier("send")
        item.submenu = sub
        return item
    }
}

// MARK: - picker window

/// A small Drive browser: folders only, deeper by double click, «↑», «Нова тека», ☆ favourite, «Вивантажити сюди».
final class DrivePicker: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static var shared: DrivePicker?
    let window: ToolWindow
    private let table = NSTableView()
    private let crumb = label("", T.digits(11.5), T.fg2)
    private let status = label("", T.ui(11.5), T.muted)
    private let star = NSButton()
    private var path = ""
    private var list: [String] = []
    private var urls: [URL]
    private var cache: [String: [String]] = [:]

    static func show(for urls: [URL]) {
        Drive.load()
        let p = DrivePicker(urls: urls)
        shared = p
        p.window.center()
        p.window.makeKeyAndOrderFront(nil)
        p.open(Drive.state.last.map { ($0 as NSString).deletingLastPathComponent } ?? Drive.state.start)
    }

    init(urls: [URL]) {
        self.urls = urls
        window = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 460), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Google Drive — куди вивантажити \(urls.count == 1 ? "«\(urls[0].lastPathComponent)»" : "\(urls.count) файлів")"
        window.isReleasedWhenClosed = false
        let root = Fill(T.bg)
        window.contentView = root
        let col = NSTableColumn(identifier: .init("f")); col.title = "Теки"
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 26
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(enter)
        table.backgroundColor = .clear
        table.setAccessibilityLabel("Теки Google Drive")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        func btn(_ t: String, _ s: Selector) -> NSButton { let b = NSButton(title: t, target: self, action: s); b.bezelStyle = .rounded; return b }
        let up = btn("↑ Вгору", #selector(goUp)), mk = btn("Нова тека…", #selector(newFolder)), go = btn("Вивантажити сюди", #selector(uploadHere))
        go.keyEquivalent = "\r"
        star.target = self; star.action = #selector(toggleStar); star.bezelStyle = .rounded
        let bar = NSStackView(views: [up, mk, star, NSView(), go]); bar.translatesAutoresizingMaskIntoConstraints = false
        crumb.lineBreakMode = .byTruncatingHead
        [crumb, scroll, status, bar].forEach(root.addSubview)
        NSLayoutConstraint.activate([
            crumb.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), crumb.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            crumb.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: crumb.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10), scroll.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -6),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14), status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            status.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])
    }

    /// The folder under the selection, else the one we are in.
    var target: String {
        let i = table.selectedRow
        return list.indices.contains(i) ? (path.isEmpty ? list[i] : path + "/" + list[i]) : path
    }

    func open(_ p: String) {
        path = p
        crumb.stringValue = "Мій диск / " + p.replacingOccurrences(of: "/", with: " / ")
        if let c = cache[p] { list = c; table.reloadData() }
        status.stringValue = "Читаю Drive…"
        Task {
            let r = await Drive.folders(in: p)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.path == p else { return }
                if let l = r.list {
                    self.cache[p] = l; self.list = l
                    self.status.stringValue = l.isEmpty ? "Тут тек нема — «Вивантажити сюди» покладе файли саме сюди" : "Подвійний клік — увійти; виділена тека — ціль, без виділення — ця"
                } else {
                    self.list = []
                    self.status.stringValue = r.error ?? ""
                    if p != "" && !r.auth { self.open("") }
                }
                self.table.reloadData()
                self.refreshStar()
            }
        }
    }

    private func refreshStar() {
        let fav = Drive.state.favorites.contains(target)
        star.title = fav ? "★ В улюблених" : "☆ В улюблені"
        star.toolTip = "«\(Drive.name(target))» — у підменю «Відправити ▸» одним кліком"
    }

    @objc func enter() { let i = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow; if list.indices.contains(i) { open(path.isEmpty ? list[i] : path + "/" + list[i]) } }
    @objc func goUp() { guard !path.isEmpty else { return }; open((path as NSString).deletingLastPathComponent) }
    @objc func toggleStar() { Drive.toggleFavorite(target); refreshStar() }
    @objc func newFolder() {
        askName(title: "Нова тека на Drive у «\(Drive.name(path))»", initial: "Нова тека", in: window) { [weak self] n in
            guard let self else { return }
            let here = self.path
            Task {
                let err = await Drive.mkdir(n, in: here)
                DispatchQueue.main.async {
                    if let err { self.status.stringValue = err; return }
                    self.cache[here] = nil
                    self.open(here.isEmpty ? n : here + "/" + n)
                }
            }
        }
    }
    @objc func uploadHere() {
        let t = target
        window.close()
        Send.drive(urls, to: t)
        DrivePicker.shared = nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { list.count }
    func tableView(_ tableView: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let v = NSTableCellView()
        let ic = symbol(Drive.state.favorites.contains(path.isEmpty ? list[row] : path + "/" + list[row]) ? "star.fill" : "folder", 13, T.fg2)
        let l = label(list[row], T.ui(13), T.fg)
        [ic, l].forEach(v.addSubview)
        NSLayoutConstraint.activate([
            ic.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6), ic.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            l.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), l.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            l.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -6),
        ])
        return v
    }
    func tableViewSelectionDidChange(_ n: Notification) { refreshStar() }
}

// MARK: - selftest (T21): real rclone against a throwaway local «drive»; nothing goes to Google or Telegram.

func t21Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T21")
    let root = dir.appendingPathComponent("drive")
    try? fm.createDirectory(at: root.appendingPathComponent("!PROJECTS/BRAVO"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: root.appendingPathComponent("!PROJECTS/АЛЬФАТЕХ"), withIntermediateDirectories: true)
    let conf = dir.appendingPathComponent("rclone.conf")
    try? "[gtest]\ntype = alias\nremote = \(root.path)\n".write(to: conf, atomically: true, encoding: .utf8)
    let files = (1...2).map { dir.appendingPathComponent("кадр_\($0).jpg") }
    for f in files { fm.createFile(atPath: f.path, contents: Data(repeating: 7, count: 30_000)) }
    let oldFile = Drive.file
    Drive.file = dir.appendingPathComponent("drive.json")
    Drive.extraEnv = ["RCLONE_CONFIG": conf.path]
    Drive.linkMaker = { "https://drive.test/" + $0 }
    defer { Drive.file = oldFile; Drive.extraEnv = [:]; Drive.linkMaker = nil; Drive.reload(); Send.openWith = nil }
    Drive.reload()
    Drive.save { $0.remote = "gtest:"; $0.favorites = []; $0.last = nil }

    func wait<T>(_ f: @escaping () async -> T) -> T {
        let sem = DispatchSemaphore(value: 0)
        var out: T?
        Task.detached { out = await f(); sem.signal() }
        sem.wait()
        return out!
    }
    let top = wait { await Drive.folders(in: "!PROJECTS") }.list ?? []
    let name = "Йолка ї"
    let mk = wait { await Drive.mkdir(name, in: "!PROJECTS/BRAVO") }
    let made = (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("!PROJECTS/BRAVO").path)) ?? []
    // Byte for byte as typed (NFC) — Drive compares bytes; NFD would make a look-alike twin.
    let nfc = made.contains { Array($0.utf8) == Array(name.precomposedStringWithCanonicalMapping.utf8) }
    let target = "!PROJECTS/BRAVO/" + name
    let one = wait { await Drive.upload(files, to: target) { _ in } }
    let again = wait { await Drive.upload([files[0]], to: target) { _ in } }
    let flat = wait { await Drive.upload(files, to: "!PROJECTS/АЛЬФАТЕХ") { _ in } }
    let there = Set((try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(target).path)) ?? [])
    let uploadOK = one.error == nil && one.links.count == 1 && one.links[0].1 == "https://drive.test/" + target
        && again.links.first?.0 == "кадр_1 (2).jpg" && there == ["кадр_1.jpg", "кадр_2.jpg", "кадр_1 (2).jpg"]
        && flat.links.count == 2 && Drive.state.last == "!PROJECTS/АЛЬФАТЕХ"
    check("Google Drive: теки читаються, «Нова тека» з кирилицею байт у байт (без NFD-двійника), вивантаження, «(2)» на зайнятій назві, у вкладену теку — одне посилання на теку, у теку клієнта — посилання на кожен файл",
          Set(top) == ["BRAVO", "АЛЬФАТЕХ"] && mk == nil && nfc && uploadOK,
          "теки \(top), нова тека \(mk ?? "ок") NFC \(nfc), посилань \(one.links.count)/\(again.links.first?.0 ?? "—")/\(flat.links.count), остання «\(Drive.state.last ?? "—")»")

    // The menu: Telegram first, then Drive — last, favourites, the picker; a favourite toggles.
    Drive.toggleFavorite("!PROJECTS/BRAVO")
    let item = Send.menuItem(for: files, window: nil)
    let titles = item?.submenu?.items.map(\.title) ?? []
    Drive.toggleFavorite("!PROJECTS/BRAVO")
    let menuOK = item?.title == "Відправити" && titles == ["Telegram…", "", "Google Drive…"] && Drive.state.favorites.isEmpty
    // Telegram gets the files (caught here — nothing opens, nothing is sent).
    var handed: ([URL], URL)?
    Send.openWith = { handed = ($0, $1) }
    Send.telegram(files + [dir.appendingPathComponent("нема.jpg")])
    let tgOK = Send.telegramApp == nil || (handed?.0 == files && handed?.1 == Send.telegramApp)
    let err = Drive.human(["Failed to create file system: didn't find section in config file"])
    check("Відправити ▸: Telegram першим (файли йдуть у твій Telegram, чат обираєш сам), один пункт «Google Drive…»; без підключення — зрозуміла підказка",
          menuOK && tgOK && err.contains("Акаунти"),
          "меню \(titles), Telegram \(Send.telegramApp == nil ? "не встановлено" : (handed != nil ? "отримав \(handed!.0.count) файли" : "ні"))")
}

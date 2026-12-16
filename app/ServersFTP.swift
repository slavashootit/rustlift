// T33: FTP and SFTP. macOS cannot mount them as disks (Finder neither), so rclone does it: `rclone nfsmount` turns the
// server into a real folder through a local NFS server — no FUSE, no administrator rights. The folder lives in
// ~/Library/Application Support/Rustlift/mounts and is unmounted, and rclone stopped, on «Від'єднати» and on quit.
// The password goes to rclone in an environment variable, never on the command line, and to the Keychain only if asked.
import AppKit
import Security

struct FTPCredentials {
    var user: String
    var password: String
    var remember: Bool
}

enum ServerKeychain {
    private static func base(host: String, port: Int, proto: CFString) -> [String: Any] {
        [kSecClass as String: kSecClassInternetPassword, kSecAttrServer as String: host, kSecAttrPort as String: port, kSecAttrProtocol as String: proto]
    }

    static func protocolFor(_ scheme: String?) -> CFString {
        switch scheme {
        case "sftp": return kSecAttrProtocolSSH
        case "ftps": return kSecAttrProtocolFTPS
        default: return kSecAttrProtocolFTP
        }
    }

    /// The saved login for this server (the first one, if there are several) and its password.
    static func saved(host: String, port: Int, scheme: String?, user: String?) -> (user: String, password: String)? {
        var q = base(host: host, port: port, proto: protocolFor(scheme))
        if let user, !user.isEmpty { q[kSecAttrAccount as String] = user }
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? [String: Any],
              let acc = d[kSecAttrAccount as String] as? String, let data = d[kSecValueData as String] as? Data,
              let pw = String(data: data, encoding: .utf8) else { return nil }
        return (acc, pw)
    }

    static func save(host: String, port: Int, scheme: String?, user: String, password: String) {
        var q = base(host: host, port: port, proto: protocolFor(scheme))
        q[kSecAttrAccount as String] = user
        let data = Data(password.utf8)
        if SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            q[kSecValueData as String] = data
            q[kSecAttrLabel as String] = "Rustlift: \(scheme ?? "ftp")://\(host):\(port)"
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}

enum FTPBridge {
    static let schemes: Set<String> = ["ftp", "ftps", "sftp"]
    static func handles(_ scheme: String?) -> Bool { scheme.map(schemes.contains) ?? false }

    struct Entry: Codable, Equatable {
        var path: String
        var address: String
        var pid: Int32
        var cache: String
        /// rclone's remote-control socket (owner only): it tells what is still being sent to the server.
        var rc: String?
    }

    static var support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Rustlift")
    static var mountsDir: URL { support.appendingPathComponent("mounts") }
    static var registryFile: URL { support.appendingPathComponent("bridge-mounts.json") }
    /// Tests put the cache in their own folder.
    static var cachesRoot: URL?
    static var cachesDir: URL { cachesRoot ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Rustlift/vfs") }
    private(set) static var entries: [Entry] = []
    private static var running: [Int32: Process] = [:]
    private static var watchdog: Timer?

    /// Tests ask here instead of showing a window; the app uses the window below.
    static var ask: (_ host: String, _ port: Int, _ scheme: String, _ user: String) -> FTPCredentials? = askWithWindow

    static var rclone: String? { Drive.rclone }

    static func entry(for path: String) -> Entry? { entries.first { $0.path == path } }
    /// The connection a folder lies on.
    static func entry(containing path: String) -> Entry? { entries.first { path == $0.path || path.hasPrefix($0.path + "/") } }

    /// rclone remembers folder lists for minutes; «Оновити теку» makes it ask the server again. Safe off the main thread.
    @discardableResult
    static func forget(_ e: Entry, folder path: String) -> Bool {
        guard let rc = e.rc, alive(e.pid) else { return false }
        let inner = path.dropFirst(e.path.count).drop { $0 == "/" }
        let body = inner.isEmpty ? [:] : ["dir": String(inner)]
        guard let d = try? JSONSerialization.data(withJSONObject: body), let json = String(data: d, encoding: .utf8) else { return false }
        return run("/usr/bin/curl", ["-s", "-f", "-m", "4", "--unix-socket", rc, "-X", "POST", "-H", "Content-Type: application/json", "-d", json,
                                     "http://localhost/vfs/forget"], timeout: 8).status == 0
    }

    static func load() {
        guard let d = try? Data(contentsOf: registryFile), let e = try? JSONDecoder().decode([Entry].self, from: d) else { entries = []; return }
        entries = e
    }

    private static func save() {
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(entries).write(to: registryFile, options: .atomic)
    }

    private static func alive(_ pid: Int32) -> Bool { pid > 0 && kill(pid, 0) == 0 }

    // MARK: running things

    static func environment(_ extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/sbin:/usr/sbin:/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
        // Nothing from the person's own rclone setup leaks into this connection.
        env["RCLONE_CONFIG"] = "/dev/null"
        for k in env.keys where k.hasPrefix("RCLONE_FTP_") || k.hasPrefix("RCLONE_SFTP_") { env[k] = nil }
        return env.merging(extra) { _, new in new }
    }

    /// Runs a tool to the end (or `timeout`) and returns what it printed.
    static func run(_ bin: String, _ args: [String], env: [String: String] = [:], input: String? = nil, timeout: TimeInterval) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.environment = environment(env)
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = out
        if input != nil { p.standardInput = inp }
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        if let input { inp.fileHandleForWriting.write(Data(input.utf8)); try? inp.fileHandleForWriting.close() }
        var data = Data()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); reader.leave() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); _ = done.wait(timeout: .now() + 2) }
        _ = reader.wait(timeout: .now() + 2)
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: words for what rclone says

    enum Failure { case login, unreachable, notFound, tls, other(String) }

    static func classify(_ text: String) -> Failure {
        let t = text.lowercased()
        if t.contains("530") || t.contains("login incorrect") || t.contains("unable to authenticate") || t.contains("permission denied (")
            || t.contains("authentication failed") || t.contains("user cannot log in") { return .login }
        if t.contains("tls") || t.contains("ssl") || t.contains("x509") || t.contains("auth tls") || t.contains("534") || t.contains("not understood") { return .tls }
        if t.contains("no such host") || t.contains("connection refused") || t.contains("i/o timeout") || t.contains("timeout") || t.contains("no route")
            || t.contains("network is unreachable") || t.contains("connection reset") { return .unreachable }
        if t.contains("550") || t.contains("directory not found") || t.contains("no such file") || t.contains("not exist") { return .notFound }
        // The last line that is a complaint, not a notice.
        let lines = text.split(separator: "\n").map(String.init)
        return .other(lines.last(where: { $0.contains("ERROR") || $0.contains("CRITICAL") || $0.contains("Failed") }) ?? lines.last ?? text)
    }

    static func words(_ f: Failure, host: String, path: String) -> String {
        switch f {
        case .login: return "Сервер не прийняв логін чи пароль. Спробуй ще раз: Rustlift спитає знову"
        case .unreachable: return "З «\(host)» не вдалося домовитися: сервер обірвав чи не підтримує з'єднання. Перевір адресу, порт і що Мак бачить цю мережу"
        case .notFound: return "На сервері нема теки «\(path)». Підключись до кореня (без шляху в адресі) й відкрий її всередині"
        case .tls: return "Сервер не домовився про шифрування з'єднання"
        case .other(let line): return "Не вдалося підключитися: \(line)"
        }
    }

    // MARK: connect

    /// Mounts an ftp://, ftps:// or sftp:// address. `done` runs on the main thread.
    static func connect(_ t: ServerTarget, task: Servers.MountTask, note: ((String) -> Void)?, done: @escaping (MountOutcome) -> Void) {
        guard let bin = rclone else {
            done(.failed("Для FTP і SFTP потрібен rclone. Постав його в Налаштуваннях (⌘,) ▸ Додатково"))
            return
        }
        let scheme = t.url.scheme ?? "ftp"
        guard let host = t.url.host else { done(.failed(ServerError.host.text)); return }
        // Already connected: go to that folder instead of mounting the same server twice.
        if let there = Servers.mounted(t.shown, in: Servers.shares()) { done(.mounted(there.path)); return }
        let port = t.url.port ?? Int(Servers.defaultPort(t.url) ?? 21)
        let path = (t.url.path.removingPercentEncoding ?? t.url.path)
        // 1. Who is logging in: the address, the Keychain, or the person (a window).
        var user = t.user ?? ""
        var password = t.password
        var remember = false
        if password == nil, let k = ServerKeychain.saved(host: host, port: port, scheme: scheme, user: t.user) { user = k.user; password = k.password }
        if password == nil {
            if user.isEmpty, let last = ServerKeychain.saved(host: host, port: port, scheme: scheme, user: nil) { user = last.user }
            guard let c = ask(host, port, scheme, user) else { done(.cancelled); return }
            user = c.user; password = c.password; remember = c.remember
        }
        guard let password else { done(.cancelled); return }
        let address = displayAddress(scheme: scheme, user: user, host: host, port: port, path: path, t: t)
        let inner = String(path.dropFirst(path.hasPrefix("/") ? 1 : 0))
        let name = mountName(host: host, port: port, path: path, scheme: scheme)
        DispatchQueue.global(qos: .userInitiated).async {
            func finish(_ o: MountOutcome) { DispatchQueue.main.async { if !task.stopped { done(o) } } }
            let kindName = scheme == "sftp" ? "sftp" : "ftp"
            let obscured = run(bin, ["obscure", "-"], input: password, timeout: 10).out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !obscured.isEmpty else { finish(.failed("rclone не зміг підготувати пароль")); return }
            var base: [String: String] = [:]
            let p = kindName.uppercased()
            base["RCLONE_\(p)_HOST"] = host
            base["RCLONE_\(p)_PORT"] = String(port)
            base["RCLONE_\(p)_USER"] = user
            base["RCLONE_\(p)_PASS"] = obscured
            // 2. The ways to talk to this server, safest first. FTP: encrypted (explicit TLS), then plain.
            var plans: [(label: String, env: [String: String], secure: Bool)] = []
            switch scheme {
            case "sftp": plans = [("SFTP", [:], true)]
            case "ftps": plans = [("FTPS", ["RCLONE_FTP_TLS": "true", "RCLONE_FTP_NO_CHECK_CERTIFICATE": "true"], true)]
            default:
                plans = [("FTP із шифруванням", ["RCLONE_FTP_EXPLICIT_TLS": "true", "RCLONE_FTP_NO_CHECK_CERTIFICATE": "true"], true),
                         ("FTP", [:], false)]
            }
            let remote = ":\(kindName):/"
            var chosen: (label: String, env: [String: String], secure: Bool)?
            var lastFailure: Failure = .other("немає відповіді")
            for plan in plans {
                if task.stopped { return }
                let r = run(bin, ["lsf", remote + inner, "--max-depth", "1", "--contimeout", "10s", "--timeout", "20s",
                                  "--retries", "1", "--low-level-retries", "1"],
                            env: base.merging(plan.env) { _, n in n }, timeout: 40)
                if r.status == 0 { chosen = plan; break }
                let f = classify(r.out)
                lastFailure = f
                if case .login = f { break }        // the server was reached and said no: another way will not change that
                // Servers that do not know encryption answer in many ways (550, 500, 534, a dropped line): all of them mean «plain, then».
                if plan.secure && scheme == "ftp" { continue }
                break
            }
            guard let plan = chosen else { finish(.failed(words(lastFailure, host: host, path: path))); return }
            if task.stopped { return }
            // 3. The mount itself.
            let fm = FileManager.default
            let mp = mountsDir.appendingPathComponent(name)
            let cache = cachesDir.appendingPathComponent(name)
            do {
                try fm.createDirectory(at: mp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            } catch { finish(.failed("Не вдалося створити теку для підключення: \(error.localizedDescription)")); return }
            let logFile = cache.appendingPathComponent("rclone.log")
            let sock = NSTemporaryDirectory() + "rl-" + String(UUID().uuidString.prefix(8)) + ".sock"
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = ["nfsmount", remote + inner, mp.path, "--vfs-cache-mode", "writes", "--cache-dir", cache.path,
                              "--volname", Servers.title(address), "--dir-cache-time", "10m", "-o", "actimeo=1", "--contimeout", "15s", "--timeout", "60s",
                              "--retries", "2", "--low-level-retries", "2", "--log-file", logFile.path, "--log-level", "NOTICE",
                              "--rc", "--rc-addr", "unix://" + sock, "--rc-no-auth"]
            proc.environment = environment(base.merging(plan.env) { _, n in n })
            proc.standardOutput = FileHandle.nullDevice; proc.standardError = FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice
            do { try proc.run() } catch { cleanupFolders(mp, cache); finish(.failed("Не вдалося запустити rclone: \(error.localizedDescription)")); return }
            DispatchQueue.main.async { task.process = proc; running[proc.processIdentifier] = proc }
            let deadline = Date().addingTimeInterval(30)
            var mounted = false
            while Date() < deadline {
                if task.stopped { proc.terminate(); _ = run("/sbin/umount", ["-f", mp.path], timeout: 8); cleanupFolders(mp, cache); return }
                if !proc.isRunning { break }
                if isMounted(mp.path) { mounted = true; break }
                usleep(250_000)
            }
            if !mounted {
                let log = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
                if proc.isRunning { proc.terminate() }
                _ = run("/sbin/umount", ["-f", mp.path], timeout: 8)
                cleanupFolders(mp, cache)
                DispatchQueue.main.async { running[proc.processIdentifier] = nil }
                let f = classify(log)
                finish(.failed(log.isEmpty ? "rclone не зміг змонтувати сервер за 30 с" : words(f, host: host, path: path)))
                return
            }
            let entry = Entry(path: mp.path, address: address, pid: proc.processIdentifier, cache: cache.path, rc: sock)
            DispatchQueue.main.async {
                entries.removeAll { $0.path == entry.path }
                entries.append(entry)
                save()
                Servers.save { $0.bridges[name] = address }
                startWatchdog()
                if remember { ServerKeychain.save(host: host, port: port, scheme: scheme, user: user, password: password) }
                if !plan.secure { Servers.warning = "Сервер не вміє шифрувати з'єднання: логін, пароль і файли йдуть відкритим текстом. Через інтернет так краще не працювати" }
                note?("Підключено через \(plan.label)")
                if case .success(let final) = Servers.parse(address) { task.target = final }
                if !task.stopped { done(.mounted(mp.path)) }
            }
        }
    }

    /// `ftp://user@host:14149/папка` — what the list and the sidebar remember (no password).
    private static func displayAddress(scheme: String, user: String, host: String, port: Int, path: String, t: ServerTarget) -> String {
        let defaultPort = Int(Servers.defaultPort(URL(string: "\(scheme)://\(host)")!) ?? 0)
        let u = user.isEmpty ? "" : user + "@"
        let pt = port == defaultPort ? "" : ":\(port)"
        let p = path == "/" ? "" : path
        return "\(scheme)://\(u)\(host)\(pt)\(p)"
    }

    private static func mountName(host: String, port: Int, path: String, scheme: String) -> String {
        var n = host
        if port != Int(Servers.defaultPort(URL(string: "\(scheme)://\(host)")!) ?? 0) { n += "-\(port)" }
        if let last = path.split(separator: "/").last { n += "-\(last)" }
        n = n.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        // A free name: an earlier connection to the same place may still be there.
        var name = n, i = 2
        while entries.contains(where: { $0.path.hasSuffix("/" + name) }) || isMounted(mountsDir.appendingPathComponent(name).path) { name = "\(n)-\(i)"; i += 1 }
        return name
    }

    static func isMounted(_ path: String) -> Bool {
        Servers.mountTable().contains { $0.on == path && $0.type == "nfs" }
    }

    private static func cleanupFolders(_ mp: URL, _ cache: URL) {
        try? FileManager.default.removeItem(at: cache)
        try? FileManager.default.removeItem(at: mp)       // an empty folder only: a live mount would refuse
    }

    // MARK: unmount, tidy up

    /// Unmounts one connection and stops its rclone. Busy ones answer with a reason in words.
    static func unmount(_ e: Entry, force: Bool = false) -> String? {
        switch tryUnmount(e, force: force) {
        case .done: stop(e); return nil
        case .busy: return "«\(Servers.title(e.address))» зайнята: закрий файли з неї й спробуй ще раз"
        case .failed(let why): return why
        }
    }

    /// One attempt, safe off the main thread: it changes no state (call `finishUnmount` on the main thread after `.done`).
    static func tryUnmount(_ e: Entry, force: Bool) -> Servers.UnmountResult {
        let r = run("/sbin/umount", force ? ["-f", e.path] : [e.path], timeout: 20)
        guard r.status != 0, isMounted(e.path) else { return .done }
        return force ? .failed("Не вдалося від'єднати навіть примусово: \(r.out.trimmingCharacters(in: .whitespacesAndNewlines))") : .busy(Servers.holders(of: e.path))
    }

    static func finishUnmount(_ e: Entry) { stop(e) }

    /// How many files rclone still has to send to the server (`nil`: it could not be asked). Safe off the main thread.
    static func pendingUploads(_ e: Entry) -> Int? {
        guard let rc = e.rc, alive(e.pid) else { return nil }
        let r = run("/usr/bin/curl", ["-s", "-m", "4", "--unix-socket", rc, "-X", "POST", "-H", "Content-Type: application/json", "-d", "{}",
                                      "http://localhost/vfs/queue"], timeout: 8)
        guard r.status == 0, let d = r.out.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let q = j["queue"] as? [Any] else { return nil }
        return q.count
    }

    private static func stop(_ e: Entry) {
        if alive(e.pid) {
            kill(e.pid, SIGTERM)
            for _ in 0..<20 where alive(e.pid) { usleep(150_000) }
            if alive(e.pid) { kill(e.pid, SIGKILL) }
        }
        running[e.pid] = nil
        if let rc = e.rc { try? FileManager.default.removeItem(atPath: rc) }
        try? FileManager.default.removeItem(atPath: e.cache)
        try? FileManager.default.removeItem(atPath: e.path)
        entries.removeAll { $0.path == e.path }
        save()
    }

    /// At launch: a connection whose rclone died (a crash) is a dead folder, take it away; a live one stays.
    static func startup() {
        load()
        for e in entries where !alive(e.pid) || !isMounted(e.path) {
            _ = run("/sbin/umount", ["-f", e.path], timeout: 10)
            stop(e)
        }
        adoptStrays()
        if !entries.isEmpty { startWatchdog() }
    }

    /// A live connection of ours that the registry forgot (a crash while writing it, an update that killed the app): take it
    /// back under control instead of leaving a mounted folder nobody can unmount from the sidebar.
    static func adoptStrays() {
        let prefix = mountsDir.path + "/"
        for m in Servers.mountTable() where m.type == "nfs" && m.on.hasPrefix(prefix) && entry(for: m.on) == nil {
            let pids = run("/usr/bin/pgrep", ["-f", "nfsmount .*" + NSRegularExpression.escapedPattern(for: m.on)], timeout: 5).out
                .split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            guard let pid = pids.first(where: { alive($0) }) else { _ = run("/sbin/umount", ["-f", m.on], timeout: 10); continue }
            let cmd = run("/bin/ps", ["-o", "command=", "-p", String(pid)], timeout: 5).out
            let name = (m.on as NSString).lastPathComponent
            let rc = cmd.range(of: #"--rc-addr unix://(\S+)"#, options: .regularExpression).map { String(cmd[$0]).dropFirst(18) }.map(String.init)
            var address = Servers.state.bridges[name] ?? ""
            if address.isEmpty {
                let remote = cmd.range(of: #"nfsmount (:s?ftp:\S*)"#, options: .regularExpression).map { String(cmd[$0]).dropFirst(9) } ?? ":ftp:/"
                let scheme = remote.hasPrefix(":sftp:") ? "sftp" : "ftp"
                let inner = remote.drop(while: { $0 != "/" })
                let vol = cmd.range(of: #"--volname (\S+)"#, options: .regularExpression).map { String(cmd[$0]).dropFirst(10) } ?? ""
                let hostPort = vol.components(separatedBy: " · ").last ?? String(vol)
                address = hostPort.isEmpty ? "" : "\(scheme)://\(hostPort)\(inner == "/" ? "" : inner)"
            }
            guard !address.isEmpty else { continue }
            entries.append(Entry(path: m.on, address: address, pid: pid, cache: cachesDir.appendingPathComponent(name).path, rc: rc))
            Servers.save { $0.bridges[name] = address }
        }
        save()
    }

    /// On quit: every connection is closed, nothing of ours is left running or mounted.
    static func shutdown() {
        watchdog?.invalidate(); watchdog = nil
        for e in entries {
            _ = run("/sbin/umount", ["-f", e.path], timeout: 8)
            stop(e)
        }
    }

    /// A dead rclone behind a live mount would freeze every look at that folder: notice at once and take it away.
    private static func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
            // Two ways to lose a connection: rclone died under a live mount, or the mount went and rclone is left running.
            let dead = entries.filter { !alive($0.pid) && isMounted($0.path) }
            let gone = entries.filter { alive($0.pid) && !isMounted($0.path) }
            guard !dead.isEmpty || !gone.isEmpty else { return }
            DispatchQueue.global().async {
                for e in dead { _ = run("/sbin/umount", ["-f", e.path], timeout: 10) }
                DispatchQueue.main.async {
                    (dead + gone).forEach { stop($0) }
                    (NSApp.delegate as? AppDelegate)?.note("З'єднання із сервером обірвалося: підключись ще раз (⌥⌘K або рядок у бічному меню)")
                    (NSApp.delegate as? AppDelegate)?.sidebar.reloadVolumes()
                    (NSApp.delegate as? AppDelegate)?.refreshSidebars()
                }
            }
        }
    }

    // MARK: the login window

    private static func askWithWindow(host: String, port: Int, scheme: String, user: String) -> FTPCredentials? {
        let a = NSAlert()
        a.messageText = "Вхід на \(host)"
        a.informativeText = "Сервер \(scheme.uppercased()) просить логін і пароль. Пароль піде лише на цей сервер. Якщо залишити галочку, його збереже Звʼязка ключів macOS."
        a.addButton(withTitle: "Підключитися")
        a.addButton(withTitle: "Скасувати")
        let u = NSTextField(frame: NSRect(x: 0, y: 60, width: 280, height: 24))
        u.placeholderString = "Логін"; u.stringValue = user
        let pw = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        pw.placeholderString = "Пароль"
        let keep = NSButton(checkboxWithTitle: "Запамʼятати в Звʼязці ключів", target: nil, action: nil)
        keep.frame = NSRect(x: 0, y: 2, width: 280, height: 22); keep.state = .on
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 88))
        [u, pw, keep].forEach(box.addSubview)
        a.accessoryView = box
        a.window.initialFirstResponder = user.isEmpty ? u : pw
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let name = u.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = pw.stringValue
        pw.stringValue = ""
        guard !name.isEmpty else { return nil }
        return FTPCredentials(user: name, password: secret, remember: keep.state == .on)
    }
}

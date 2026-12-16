// «Підключитися до сервера» (T33), як у Finder: адреса → macOS сама питає логін і пароль (Звʼязка ключів) і монтує теку
// в /Volumes. Rustlift паролів не бачить і не зберігає: у списку лише адреси без пароля.
import AppKit
import Network
import NetFS

/// What the person typed, made into something the system can mount.
struct ServerTarget: Equatable {
    /// `smb://nas.local/Монтаж` — without a password, path percent-encoded.
    let url: URL
    let user: String?
    /// Only for this one mount, never written anywhere.
    let password: String?
    /// The scheme was not typed: smb is a guess, and a port of its own lets Rustlift look at what really answers there.
    var guessed = false

    /// The address as it is shown and remembered: no password, readable Cyrillic.
    var shown: String { Servers.display(url) }
}

enum ServerError: Error, Equatable {
    case empty
    case scheme(String)
    case host
    var text: String {
        switch self {
        case .empty: return "Впиши адресу сервера, наприклад smb://192.168.1.10/Монтаж"
        case .scheme(let s):
            return "Схема «\(s)://» не підходить. Підходять smb://, afp://, nfs://, http(s):// (WebDAV), ftp://, sftp://, vnc://"
        case .host: return "У адресі нема імені чи IP сервера. Приклад: smb://192.168.1.10/Монтаж"
        }
    }
}

/// A network folder that is mounted right now.
struct Share: Equatable {
    let name: String
    let path: String
    /// `smb://nas.local/Монтаж` as the system remembers it.
    let remote: String
    let fs: String
}

/// How a mount attempt ended.
enum MountOutcome: Equatable {
    case mounted(String)
    /// Not a disk (vnc://): the system opened it.
    case handedOff
    case cancelled
    case failed(String)
}

enum Servers {
    struct State: Codable, Equatable {
        var favorites: [String] = []
        var recent: [String] = []
        /// FTP/SFTP folder name under Rustlift/mounts → the address behind it, so a favourite folder on a server can reconnect it.
        var bridges: [String: String] = [:]

        init(favorites: [String] = [], recent: [String] = [], bridges: [String: String] = [:]) {
            self.favorites = favorites; self.recent = recent; self.bridges = bridges
        }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            favorites = try c.decodeIfPresent([String].self, forKey: .favorites) ?? []
            recent = try c.decodeIfPresent([String].self, forKey: .recent) ?? []
            bridges = try c.decodeIfPresent([String: String].self, forKey: .bridges) ?? [:]
        }
    }

    static let schemes: Set<String> = ["smb", "afp", "nfs", "http", "https", "vnc", "ftp", "ftps", "sftp"]
    static let recentLimit = 10

    static var file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Rustlift/servers.json")
    private(set) static var state = State()

    static func load() {
        guard let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(State.self, from: d) else { state = State(); return }
        state = s
    }

    static func save(_ change: (inout State) -> Void) {
        change(&state)
        state.recent = Array(state.recent.prefix(recentLimit))
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(state).write(to: file, options: .atomic)
    }

    // MARK: address

    /// «192.168.1.10/Монтаж», «\\nas\Монтаж», «smb://user:пароль@nas.local/Монтаж» → a target the system can mount.
    static func parse(_ raw: String) -> Result<ServerTarget, ServerError> {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return .failure(.empty) }
        // A Windows address: \\server\share
        var guessed = false
        if s.hasPrefix("\\\\") { s = "smb://" + s.dropFirst(2).replacingOccurrences(of: "\\", with: "/") }
        if !s.contains("://") { s = "smb://" + s; guessed = true }
        guard let sep = s.range(of: "://") else { return .failure(.empty) }
        let scheme = s[s.startIndex..<sep.lowerBound].lowercased()
        guard schemes.contains(scheme) else { return .failure(.scheme(scheme)) }
        let rest = String(s[sep.upperBound...])
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var authority = String(rest[rest.startIndex..<slash])
        let tail = String(rest[slash...])
        var user: String?, pass: String?
        if let at = authority.lastIndex(of: "@") {
            let cred = String(authority[authority.startIndex..<at])
            authority = String(authority[authority.index(after: at)...])
            if let colon = cred.firstIndex(of: ":") {
                user = String(cred[cred.startIndex..<colon]); pass = String(cred[cred.index(after: colon)...])
            } else { user = cred }
        }
        let host = authority.hasPrefix("[") ? authority : String(authority.split(separator: ":", maxSplits: 1).first ?? "")
        guard !host.isEmpty else { return .failure(.host) }
        let path = encodePath(tail)
        let userPart = user.flatMap { $0.isEmpty ? nil : encodeUser($0) }.map { $0 + "@" } ?? ""
        guard let url = URL(string: "\(scheme)://\(userPart)\(authority)\(path)") else { return .failure(.host) }
        return .success(ServerTarget(url: url, user: user.flatMap { $0.isEmpty ? nil : $0.removingPercentEncoding ?? $0 },
                                     password: pass.flatMap { $0.isEmpty ? nil : $0.removingPercentEncoding ?? $0 }, guessed: guessed))
    }

    /// Cyrillic and spaces get percent-encoded once; an address that is already encoded stays as it is.
    static func encodePath(_ p: String) -> String {
        let t = p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
        if t.range(of: "%[0-9A-Fa-f]{2}", options: .regularExpression) != nil { return t }
        return t.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? t
    }

    private static func encodeUser(_ u: String) -> String {
        if u.range(of: "%[0-9A-Fa-f]{2}", options: .regularExpression) != nil { return u }
        return u.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? u
    }

    /// `smb://nas.local/Монтаж` for people (the stored form stays encoded).
    static func display(_ url: URL) -> String { url.absoluteString.removingPercentEncoding ?? url.absoluteString }

    /// (host, folder) of an address in any spelling — encoded or readable, with or without user and scheme.
    static func split(_ address: String) -> (host: String, path: String) {
        var rest = address
        if let r = rest.range(of: "://") { rest = String(rest[r.upperBound...]) }
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var auth = String(rest[rest.startIndex..<slash])
        var path = String(rest[slash...])
        if let at = auth.lastIndex(of: "@") { auth = String(auth[auth.index(after: at)...]) }
        // host:port — two services on one host are two different servers
        path = path.removingPercentEncoding ?? path
        while path.hasSuffix("/") { path.removeLast() }
        return (auth, path)
    }

    /// «Монтаж · nas.local» for the sidebar; the host alone when there is no folder in the address.
    static func title(_ address: String) -> String {
        let (host, path) = split(address)
        guard let last = path.split(separator: "/").last else { return host.isEmpty ? address : host }
        return "\(last) · \(host)"
    }

    /// host + folder, lower-case, no user and no scheme: the key two spellings of one server share.
    static func key(_ address: String) -> String {
        let (host, path) = split(address)
        return host.lowercased() + path.lowercased()
    }

    // MARK: lists

    static func isFavorite(_ address: String) -> Bool { state.favorites.contains { key($0) == key(address) } }

    static func addFavorite(_ address: String) {
        guard !isFavorite(address) else { return }
        save { $0.favorites.append(address) }
    }

    static func removeFavorite(_ address: String) { save { $0.favorites.removeAll { key($0) == key(address) } } }

    static func removeRecent(_ address: String) { save { $0.recent.removeAll { key($0) == key(address) } } }

    static func remember(_ address: String) {
        save { s in
            s.recent.removeAll { key($0) == key(address) }
            s.recent.insert(address, at: 0)
            // A saved server that was written with a wrong guess («smb://» for an FTP server) is corrected by a connection that worked.
            if let i = s.favorites.firstIndex(where: { key($0) == key(address) }), s.favorites[i] != address { s.favorites[i] = address }
        }
    }

    /// For a folder inside a mounted FTP/SFTP server: the address to connect again and the path inside the server's folder.
    static func bridgeTarget(for path: String) -> (address: String, inner: String)? {
        let root = FTPBridge.mountsDir.path + "/"
        guard path.hasPrefix(root) else { return nil }
        let rest = path.dropFirst(root.count)
        let name = String(rest.split(separator: "/").first ?? "")
        guard !name.isEmpty, let address = state.bridges[name] else { return nil }
        return (address, String(rest.dropFirst(name.count)))
    }

    static func clearRecent() { save { $0.recent = [] } }

    /// The list in the window: favourites first, then recent ones that are not favourites.
    static var rows: [(address: String, favorite: Bool)] {
        state.favorites.map { ($0, true) } + state.recent.filter { r in !isFavorite(r) }.map { ($0, false) }
    }

    // MARK: what is mounted

    /// File systems of network folders, and the name the person knows them by.
    static let remoteTypes: [String: String] = ["smbfs": "SMB", "afpfs": "AFP", "nfs": "NFS", "webdav": "WebDAV"]

    struct MountLine { let on: String; let type: String; let from: String }

    /// The system's mount table, read at once (no waiting for servers).
    static func mountTable() -> [MountLine] {
        // getfsstat into our own buffer: getmntinfo shares one buffer between threads, and this is asked from several.
        let room = getfsstat(nil, 0, MNT_NOWAIT)
        guard room > 0 else { return [] }
        var table = Array(repeating: statfs(), count: Int(room) + 4)
        let n = min(getfsstat(&table, Int32(table.count * MemoryLayout<statfs>.stride), MNT_NOWAIT), Int32(table.count))
        guard n > 0 else { return [] }
        func text<T>(_ field: T) -> String {
            var f = field
            return withUnsafeBytes(of: &f) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        }
        return (0..<Int(n)).map { MountLine(on: text(table[$0].f_mntonname), type: text(table[$0].f_fstypename), from: text(table[$0].f_mntfromname)) }
    }

    /// Does this path lie on a network folder? Read from the mount table only, so it never waits for the server.
    static func isRemote(_ path: String) -> Bool { remoteRoot(of: path) != nil }

    static func remoteRoot(of path: String) -> String? { remoteRoot(of: path, in: mountTable()) }

    static func remoteRoot(of path: String, in table: [MountLine]) -> String? {
        guard let m = table.filter({ $0.on == "/" || path == $0.on || path.hasPrefix($0.on + "/") }).max(by: { $0.on.count < $1.on.count }),
              remoteTypes[m.type] != nil else { return nil }
        return m.on
    }

    /// Network folders: under /Volumes (smb, afp, nfs, WebDAV) and the FTP/SFTP folders Rustlift mounts itself.
    /// Read from the mount table: it is exact the moment a mount happens (the system's list of volumes lags behind).
    static func shares() -> [Share] {
        var out: [Share] = []
        for m in mountTable() {
            if let label = remoteTypes[m.type], m.on.hasPrefix("/Volumes/"), !m.on.dropFirst(9).hasPrefix(".") {
                let url = URL(fileURLWithPath: m.on, isDirectory: true)
                let remote = (try? url.resourceValues(forKeys: [.volumeURLForRemountingKey]))?.volumeURLForRemounting?.absoluteString
                    ?? remoteAddress(type: m.type, from: m.from)
                out.append(Share(name: url.lastPathComponent, path: m.on, remote: remote, fs: label))
            } else if m.type == "nfs", let e = FTPBridge.entry(for: m.on) {
                out.append(Share(name: title(e.address), path: m.on, remote: e.address, fs: e.address.hasPrefix("sftp") ? "SFTP" : "FTP"))
            }
        }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The address behind a mount-table line, when the system will not say it: «//user@host/share», «host:/export», a WebDAV URL.
    static func remoteAddress(type: String, from: String) -> String {
        switch type {
        case "smbfs": return "smb:" + from.replacingOccurrences(of: "GUEST:@", with: "")
        case "nfs": if let c = from.firstIndex(of: ":") { return "nfs://" + from[from.startIndex..<c] + from[from.index(after: c)...] } else { return "" }
        case "webdav": return from
        default: return ""
        }
    }

    /// The mounted share this address already is, if any.
    static func mounted(_ address: String, in list: [Share]) -> Share? { list.first { !$0.remote.isEmpty && key($0.remote) == key(address) } }

    /// The share a folder lies on.
    static func share(containing path: String, in list: [Share]) -> Share? {
        list.filter { path == $0.path || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
    }

    // MARK: mount

    /// Human words for what NetFS answered (errno values, or the system's own cancel).
    static func explain(_ code: Int32, address: String) -> String {
        switch code {
        case 80, 81, 13, 1: return "Сервер не пустив: логін чи пароль не підійшли. Спробуй ще раз — macOS спитає знову"
        case 2, 6, 22: return "На сервері нема такої теки чи спільного доступу. Перевір кінець адреси: «\(display(URL(string: address) ?? URL(fileURLWithPath: "/")))»"
        case 60, 61, 64, 65, 51, 50, 57: return "Сервер не відповідає. Перевір адресу, що він увімкнений і що Мак у тій самій мережі"
        case 17: return "Ця тека вже підключена"
        default: return "Не вдалося підключитися (\(String(cString: strerror(code))), код \(code))"
        }
    }

    typealias Request = UnsafeMutableRawPointer

    /// One attempt to connect: first a quick look whether anything answers at the address, then the system mount.
    final class MountTask {
        var request: Request?
        var probe: NWConnection?
        var timer: DispatchWorkItem?
        /// FTP and SFTP go through rclone: the process that is mounting right now.
        var process: Process?
        /// What was really connected to (the scheme may have been found out on the way).
        var target: ServerTarget?
        private(set) var stopped = false
        func cancel() {
            stopped = true
            timer?.cancel(); timer = nil
            probe?.cancel(); probe = nil
            process?.terminate(); process = nil
            Servers.cancel(request); request = nil
        }
    }

    /// Said once after a connection (the status line shows it): «пароль іде відкритим текстом».
    static var warning: String?
    static func takeWarning() -> String? { defer { warning = nil }; return warning }

    /// The port a scheme talks on when the address names none (nfs and vnc are not looked at: they use other ways).
    static func defaultPort(_ url: URL) -> UInt16? {
        if let p = url.port { return UInt16(exactly: p) }
        return schemePort(url.scheme)
    }

    static func schemePort(_ scheme: String?) -> UInt16? {
        switch scheme {
        case "smb": return 445
        case "afp": return 548
        case "http": return 80
        case "https": return 443
        case "ftp": return 21
        case "ftps": return 990
        case "sftp": return 22
        default: return nil
        }
    }

    /// Does anything answer at host:port? `nil` = yes (or we cannot tell: then the system gets its turn), else the reason in words.
    static func probe(host: String, port: UInt16, timeout: TimeInterval, task: MountTask, done: @escaping (String?) -> Void) {
        guard let p = NWEndpoint.Port(rawValue: port) else { done(nil); return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        task.probe = conn
        var finished = false
        func finish(_ why: String?) {
            guard !finished, !task.stopped else { return }
            finished = true
            conn.cancel(); task.probe = nil
            task.timer?.cancel(); task.timer = nil
            done(why)
        }
        func explain(_ e: NWError) -> String? {
            switch e {
            case .posix(let c) where c == .ECONNREFUSED:
                return "Сервер «\(host)» на порту \(port) відмовляє у з'єднанні: там нічого не слухає. Перевір порт в адресі (наприклад \(host):5006) і протокол: smb, https, afp…"
            case .posix(let c) where c == .EHOSTUNREACH || c == .ENETUNREACH || c == .ENETDOWN || c == .EHOSTDOWN:
                return "До «\(host)» немає дороги: Мак не бачить цієї мережі. Підключись до потрібної Wi-Fi або увімкни VPN і спробуй ще раз"
            case .dns(let code) where code == -65570:
                return "macOS не дозволила Rustlift доступ до локальної мережі. Дозволь: Системні параметри ▸ Конфіденційність і безпека ▸ Локальна мережа ▸ Rustlift"
            case .dns:
                return "Не знайшов сервер «\(host)»: перевір, чи адреса без помилок і чи є інтернет"
            default:
                return nil
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(nil)
            case .failed(let e): finish(explain(e))
            case .waiting(let e): if let why = explain(e) { finish(why) }
            default: break
            }
        }
        let item = DispatchWorkItem {
            finish("Сервер «\(host)» не відповідає на порту \(port) уже \(Int(timeout)) с. Схоже, він доступний лише з потрібної мережі (офіс, VPN) або працює на іншому порту: його можна дописати до адреси, наприклад \(host):5006. Адресу й порт підкаже той, хто налаштовував сервер")
        }
        task.timer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)
        conn.start(queue: .main)
    }

    /// What a server says first (FTP and SSH greet at once) or answers to a plain HTTP request, as a scheme.
    static func classify(banner: Data) -> String? {
        let head = String(decoding: banner.prefix(8), as: UTF8.self)
        if head.hasPrefix("220") { return "ftp" }
        if head.hasPrefix("SSH-") { return "sftp" }
        if head.hasPrefix("HTTP/") { return "http" }
        if banner.count >= 2, banner[banner.startIndex] == 0x15 || banner[banner.startIndex] == 0x16, banner[banner.startIndex + 1] == 0x03 { return "https" }
        return nil
    }

    /// Port numbers that name the protocol on their own.
    static let knownPorts: [UInt16: String] = [21: "ftp", 22: "sftp", 445: "smb", 548: "afp", 2049: "nfs", 80: "http", 8080: "http", 5005: "http",
                                               443: "https", 5006: "https", 8443: "https"]

    /// Asks the port what it is: greeting first, then a plain HTTP request. `nil` = no idea (the caller keeps its guess).
    static func sniff(host: String, port: UInt16, task: MountTask, done: @escaping (String?) -> Void) {
        guard let p = NWEndpoint.Port(rawValue: port) else { done(nil); return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        task.probe = conn
        var finished = false
        func finish(_ scheme: String?) {
            guard !finished, !task.stopped else { return }
            finished = true
            conn.cancel(); task.probe = nil
            done(scheme)
        }
        func listen(_ seconds: Double, then: @escaping () -> Void) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { data, _, _, error in
                if let data, !data.isEmpty { finish(classify(banner: data)) } else if error != nil { finish(nil) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { if !finished { then() } }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                listen(2.0) {
                    // Silent server: ask it as a web server would be asked.
                    conn.send(content: Data("OPTIONS / HTTP/1.0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish(nil) }
                }
            case .failed, .waiting: finish(nil)
            default: break
            }
        }
        conn.start(queue: .main)
    }

    /// Does this address need a look at what answers on its port? A scheme that was not typed (smb is only a guess), or
    /// smb/afp on a port that is not theirs (a FTP server behind `smb://host:14149`).
    static func needsSniff(_ t: ServerTarget) -> Bool {
        guard t.url.host != nil, let port = t.url.port else { return false }
        if t.guessed { return true }
        return ["smb", "afp"].contains(t.url.scheme ?? "") && UInt16(exactly: port) != schemePort(t.url.scheme)
    }

    /// The address with the scheme that really answers on its port (or the address itself when there is nothing to find out).
    static func resolve(_ t: ServerTarget, task: MountTask = MountTask(), done: @escaping (ServerTarget) -> Void) {
        guard needsSniff(t), let host = t.url.host, let port = t.url.port.flatMap({ UInt16(exactly: $0) }) else { done(t); return }
        sniff(host: host, port: port, task: task) { found in
            let scheme = found ?? (t.guessed ? knownPorts[port] : nil)
            if let scheme, scheme != t.url.scheme { done(retarget(t, scheme: scheme)) } else { done(t) }
        }
    }

    /// The same address with another scheme: `smb://h:14149/x` → `ftp://h:14149/x`.
    static func retarget(_ t: ServerTarget, scheme: String) -> ServerTarget {
        let s = t.url.absoluteString
        guard let r = s.range(of: "://"), let url = URL(string: scheme + "://" + s[r.upperBound...]) else { return t }
        return ServerTarget(url: url, user: t.user, password: t.password, guessed: false)
    }

    static func kind(_ scheme: String?) -> String {
        switch scheme {
        case "ftp", "ftps": return "FTP"
        case "sftp": return "SFTP"
        case "http", "https": return "WebDAV"
        case "smb": return "SMB"
        case "afp": return "AFP"
        case "nfs": return "NFS"
        default: return "мережевий"
        }
    }

    /// Starts the connection; macOS shows its own sign-in window when the server wants one. `done` runs on the main thread.
    /// `note` reports what Rustlift has found out on the way («Це FTP-сервер»).
    @discardableResult
    static func mount(_ t: ServerTarget, allowUI: Bool = true, guest: Bool = false, look: Bool = true, note: ((String) -> Void)? = nil,
                      done: @escaping (MountOutcome) -> Void) -> MountTask {
        let task = MountTask()
        task.target = t
        if t.url.scheme == "vnc" {
            // Screen sharing is not a disk: hand it to the system.
            done(NSWorkspace.shared.open(t.url) ? .handedOff : .failed("Не вдалося відкрити «Спільний екран»"))
            return task
        }
        func start(_ t: ServerTarget) {
            guard !task.stopped else { return }
            task.target = t
            if FTPBridge.handles(t.url.scheme) {
                FTPBridge.connect(t, task: task, note: note, done: done)
            } else {
                task.request = netfsMount(t, allowUI: allowUI, guest: guest, done: done)
            }
        }
        func afterLook() {
            guard !task.stopped else { return }
            resolve(t, task: task) { found in
                if found.url.scheme != t.url.scheme { note?("Це \(kind(found.url.scheme))-сервер, підключаю як \(found.url.scheme ?? "")://") }
                start(found)
            }
        }
        if look, let host = t.url.host, let port = defaultPort(t.url) {
            probe(host: host, port: port, timeout: 6, task: task) { why in
                if let why { done(.failed(why)) } else { afterLook() }
            }
        } else { afterLook() }
        return task
    }

    private static func netfsMount(_ t: ServerTarget, allowUI: Bool, guest: Bool, done: @escaping (MountOutcome) -> Void) -> Request? {
        let open = NSMutableDictionary()
        // Tests pass `allowUI: false`: no system window, so nothing waits for a click.
        open["UIOption"] = allowUI ? "AllowUI" : "NoUI"
        if guest { open["Guest"] = true }
        let mountOptions = NSMutableDictionary()
        var req: Request?
        let address = t.url.absoluteString
        let rc = NetFSMountURLAsync(t.url as CFURL, nil, t.user as CFString?, t.password as CFString?, open, mountOptions, &req,
                                    DispatchQueue.main) { status, _, mountpoints in
            DispatchQueue.main.async {
                let points = (mountpoints as? [String]) ?? []
                if status == 0 || status == 17, let p = points.first ?? mounted(address, in: shares())?.path {
                    done(.mounted(p))
                } else if status == 89 || status == -128 {
                    done(.cancelled)
                } else {
                    done(.failed(explain(status, address: address)))
                }
            }
        }
        if rc != 0 { done(.failed(explain(rc, address: address))); return nil }
        return req
    }

    static func cancel(_ r: Request?) { if let r { NetFSMountURLCancel(r) } }

    enum UnmountResult: Equatable {
        case done
        /// Somebody has files open on it (the names of the programs, when they could be found).
        case busy([String])
        case failed(String)
    }

    /// Who has files open on this folder's file system (one quick look, no walk through the tree).
    static func holders(of path: String) -> [String] {
        let out = FTPBridge.run("/usr/sbin/lsof", ["-w", "-F", "c", "--", path], timeout: 6).out
        var names: [String] = []
        for line in out.split(separator: "\n") where line.hasPrefix("c") {
            let n = String(line.dropFirst())
            if !n.isEmpty, !names.contains(n) { names.append(n) }
        }
        return names
    }

    /// One try, safe off the main thread. After `.done` call `afterUnmount` on the main thread.
    static func tryUnmount(_ s: Share, force: Bool) -> UnmountResult {
        if let e = FTPBridge.entry(for: s.path) { return FTPBridge.tryUnmount(e, force: force) }
        if force {
            let r = FTPBridge.run("/sbin/umount", ["-f", s.path], timeout: 20)
            return r.status == 0 || !mountTable().contains { $0.on == s.path } ? .done : .failed(r.out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        do { try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: s.path)); return .done } catch {
            return .busy(holders(of: s.path))
        }
    }

    /// Main thread, after a successful unmount: the bridge of an FTP/SFTP folder is stopped and tidied.
    static func afterUnmount(_ s: Share) { if let e = FTPBridge.entry(for: s.path) { FTPBridge.finishUnmount(e) } }

    /// Unmount a share; busy ones answer with a reason in words.
    static func unmount(_ s: Share) -> String? {
        switch tryUnmount(s, force: false) {
        case .done: afterUnmount(s); return nil
        case .busy: return "«\(s.name)» зайнята: закрий файли з неї й спробуй ще раз"
        case .failed(let why): return why
        }
    }
}

// MARK: - the window

final class ServerWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate {
    static var shared: ServerWindow?
    let window: ToolWindow
    let field = NSTextField()
    private let table = NSTableView()
    private let status = label("", T.ui(11.5), T.muted)
    private let go = NSButton()
    private let keep = NSButton(checkboxWithTitle: "Тримати в бічному меню", target: nil, action: nil)
    private let cancel = NSButton()
    private let spinner = NSProgressIndicator()
    private let add = NSButton()
    private let remove = NSButton()
    private var rows: [(address: String, favorite: Bool)] = []
    private var task: Servers.MountTask?
    private var slowHint: DispatchWorkItem?
    private var busy = false
    private var hasError = false
    /// Each attempt has a number; a late answer of an attempt that was stopped is ignored.
    private var attempt = 0
    /// Called with the mount point when a share is connected.
    var onMounted: ((String) -> Void)?
    /// The saved list changed: the sidebar draws it too.
    var onChange: (() -> Void)?

    static func show(onMounted: @escaping (String) -> Void, onChange: @escaping () -> Void = {}) {
        Servers.load()
        let w = shared ?? ServerWindow()
        shared = w
        w.onMounted = onMounted
        w.onChange = onChange
        w.reload()
        if !w.window.isVisible { w.window.center() }
        w.window.makeKeyAndOrderFront(nil)
        w.window.makeFirstResponder(w.field)
    }

    override init() {
        window = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "Підключитися до сервера"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let root = Fill(T.bg)
        window.contentView = root

        let addressL = label("Адреса сервера", T.ui(11.5, .semibold), T.muted)
        field.placeholderString = "smb://192.168.1.10/Монтаж"
        field.font = T.digits(13)
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setAccessibilityLabel("Адреса сервера")
        field.target = self; field.action = #selector(connect)
        let hint = NSTextField(wrappingLabelWithString: "Підходять smb://, afp://, nfs://, http(s):// (WebDAV), ftp://, sftp:// і vnc://. Схему можна не писати: Rustlift сам визначить, що це за сервер. Логін і пароль спитає macOS або Rustlift, зберігає їх Звʼязка ключів.")
        hint.font = T.ui(11.5); hint.textColor = T.muted
        hint.translatesAutoresizingMaskIntoConstraints = false
        let listL = label("Обрані й недавні", T.ui(11.5, .semibold), T.muted)

        let col = NSTableColumn(identifier: .init("a")); col.title = "Сервери"
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 28
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(connectRow)
        table.backgroundColor = .clear
        table.setAccessibilityLabel("Обрані й недавні сервери")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        scroll.borderType = .lineBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        func small(_ b: NSButton, _ symbolName: String, _ tip: String, _ sel: Selector) {
            b.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tip)
            b.bezelStyle = .smallSquare; b.target = self; b.action = sel; b.toolTip = tip
            b.setAccessibilityLabel(tip)
            b.translatesAutoresizingMaskIntoConstraints = false
        }
        small(add, "plus", "Додати адресу з поля в обрані", #selector(addFavorite))
        small(remove, "minus", "Прибрати виділений рядок зі списку", #selector(removeRow))
        // The reason a connection failed can take three lines: it wraps instead of being cut.
        status.cell?.wraps = true
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 4
        status.preferredMaxLayoutWidth = 440
        // A long line must never widen the window.
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        keep.state = .on
        keep.toolTip = "Після підключення сервер лишається в бічному меню під дисками: наступного разу один клік. Прибрати: правий клік ▸ «Прибрати з обраних серверів»"
        keep.translatesAutoresizingMaskIntoConstraints = false
        go.title = "Підключитися"; go.bezelStyle = .rounded; go.keyEquivalent = "\r"; go.target = self; go.action = #selector(connect)
        cancel.title = "Скасувати"; cancel.bezelStyle = .rounded; cancel.keyEquivalent = "\u{1b}"; cancel.target = self; cancel.action = #selector(close)
        [go, cancel].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }

        [addressL, field, hint, listL, scroll, add, remove, status, spinner, keep, go, cancel].forEach(root.addSubview)
        NSLayoutConstraint.activate([
            addressL.topAnchor.constraint(equalTo: root.topAnchor, constant: 16), addressL.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            field.topAnchor.constraint(equalTo: addressL.bottomAnchor, constant: 6),
            field.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), field.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            hint.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 6),
            hint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), hint.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            listL.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 16), listL.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.topAnchor.constraint(equalTo: listL.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: add.topAnchor, constant: -6),
            add.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), add.widthAnchor.constraint(equalToConstant: 26),
            add.heightAnchor.constraint(equalToConstant: 22),
            remove.leadingAnchor.constraint(equalTo: add.trailingAnchor, constant: 4), remove.widthAnchor.constraint(equalToConstant: 26),
            remove.heightAnchor.constraint(equalToConstant: 22), remove.centerYAnchor.constraint(equalTo: add.centerYAnchor),
            add.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -10),
            spinner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16), spinner.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), status.trailingAnchor.constraint(equalTo: spinner.leadingAnchor, constant: -8),
            status.bottomAnchor.constraint(equalTo: go.topAnchor, constant: -12),
            go.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16), go.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            cancel.trailingAnchor.constraint(equalTo: go.leadingAnchor, constant: -8), cancel.centerYAnchor.constraint(equalTo: go.centerYAnchor),
            keep.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), keep.centerYAnchor.constraint(equalTo: go.centerYAnchor),
        ])
    }

    func reload() {
        rows = Servers.rows
        table.reloadData()
        refreshButtons()
        if !busy { setStatus(rows.isEmpty ? "Список порожній: тут зʼявляться недавні сервери. «＋» робить адресу обраною" : "Клік по рядку — підставити адресу, подвійний — підключитися", error: false) }
    }

    private func setStatus(_ s: String, error: Bool) {
        status.stringValue = s
        status.textColor = error ? T.bad : T.muted
        hasError = error
    }

    private func refreshButtons() {
        let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
        var canAdd = false
        if !typed.isEmpty, case .success(let t) = Servers.parse(typed) { canAdd = !Servers.isFavorite(t.shown) }
        add.isEnabled = canAdd && !busy
        remove.isEnabled = table.selectedRow >= 0 && !busy
        go.isEnabled = !busy
        field.isEnabled = !busy
    }

    // MARK: actions

    @objc func connect() {
        guard !busy else { return }
        switch Servers.parse(field.stringValue) {
        case .failure(let e): setStatus(e.text, error: true); window.makeFirstResponder(field)
        case .success(let t): start(t)
        }
    }

    func start(_ t: ServerTarget) {
        busy = true
        attempt += 1
        let mine = attempt
        spinner.startAnimation(nil)
        setStatus("Підключаюся до \(t.shown)… Якщо сервер спитає пароль, macOS покаже своє вікно", error: false)
        cancel.title = "Зупинити"
        refreshButtons()
        slowHint?.cancel()
        let hint = DispatchWorkItem { [weak self] in
            guard let self, self.busy, mine == self.attempt else { return }
            self.setStatus("Відповіді довго нема. Якщо macOS показала своє вікно (пароль, помилка), відповідь там. Інакше натисни «Зупинити»", error: false)
        }
        slowHint = hint
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: hint)
        task = Servers.mount(t, note: { [weak self] text in
            guard let self, mine == self.attempt else { return }
            self.setStatus(text, error: false)
        }) { [weak self] outcome in
            guard let self, mine == self.attempt else { return }
            let used = self.task?.target ?? t     // the scheme may have been found out on the way
            self.slowHint?.cancel()
            self.busy = false
            self.task = nil
            self.spinner.stopAnimation(nil)
            self.cancel.title = "Скасувати"
            // The list first, the message after it: `reload` writes the idle hint into the same line.
            self.reload()
            switch outcome {
            case .mounted(let path):
                Servers.remember(used.shown)
                if self.keep.state == .on { Servers.addFavorite(used.shown) }
                self.window.orderOut(nil)
                self.field.stringValue = ""
                self.onMounted?(path)
            case .handedOff:
                Servers.remember(used.shown)
                self.window.orderOut(nil)
            case .cancelled:
                self.setStatus("Не підключено", error: false)
            case .failed(let why):
                self.setStatus(why, error: true)
            }
        }
    }

    @objc func connectRow() {
        let i = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard rows.indices.contains(i) else { return }
        field.stringValue = rows[i].address
        connect()
    }

    @objc func addFavorite() {
        guard case .success(let t) = Servers.parse(field.stringValue) else { return }
        add.isEnabled = false
        // The scheme may be only a guess: ask the port first, so the saved address is the right one.
        Servers.resolve(t) { [weak self] found in
            Servers.addFavorite(found.shown)
            self?.reload()
            self?.onChange?()
        }
    }

    @objc func removeRow() {
        let i = table.selectedRow
        guard rows.indices.contains(i) else { return }
        let r = rows[i]
        if r.favorite { Servers.removeFavorite(r.address) } else { Servers.removeRecent(r.address) }
        reload()
        onChange?()
    }

    @objc func close() {
        if busy { stop(); return }
        window.orderOut(nil)
    }

    /// «Зупинити»: the attempt is dropped at once, without waiting for the system to answer (it may be showing its own window).
    private func stop() {
        task?.cancel()
        slowHint?.cancel()
        attempt += 1
        task = nil
        busy = false
        spinner.stopAnimation(nil)
        cancel.title = "Скасувати"
        reload()
        setStatus("Підключення зупинено", error: false)
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let v = NSTableCellView()
        let ic = symbol(r.favorite ? "star.fill" : "clock", 12, r.favorite ? T.accent : T.muted)
        let l = label(r.address, T.digits(12.5), T.fg)
        l.lineBreakMode = .byTruncatingMiddle
        [ic, l].forEach(v.addSubview)
        NSLayoutConstraint.activate([
            ic.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6), ic.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            ic.widthAnchor.constraint(equalToConstant: 16),
            l.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 8), l.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            l.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -6),
        ])
        v.setAccessibilityLabel("\(r.favorite ? "Обраний" : "Недавній") сервер \(r.address)")
        return v
    }
    func tableViewSelectionDidChange(_ n: Notification) {
        let i = table.selectedRow
        if rows.indices.contains(i), !busy { field.stringValue = rows[i].address }
        refreshButtons()
    }

    func controlTextDidChange(_ obj: Notification) {
        if !busy { refreshButtons(); if hasError { reload() } }
    }

    func windowWillClose(_ notification: Notification) { if busy { stop() } }
}

// MARK: - the app side: menus, palette, sidebar, opening

extension AppDelegate {
    /// ⌥⌘K / «Перехід ▸ Підключитися до сервера…»: the window; a connected share opens in the active pane.
    func showServers() {
        search.hide()
        jump.hide()
        palette.hide()
        ServerWindow.show(onMounted: { [weak self] path in self?.openShare(path) }, onChange: { [weak self] in self?.refreshSidebars() })
    }

    func openShare(_ path: String, inner: String = "") {
        sidebar.reloadVolumes()
        window.makeKeyAndOrderFront(nil)
        active.go(URL(fileURLWithPath: path + inner, isDirectory: true))
        active.focusContent()
        note("Підключено «\(URL(fileURLWithPath: path, isDirectory: true).lastPathComponent)»")
        refreshSidebars()
        if let why = Servers.takeWarning() {
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = "Це з'єднання не зашифроване"
            a.informativeText = why
            a.addButton(withTitle: "Зрозуміло")
            a.beginSheetModal(for: window)
        }
    }

    func refreshSidebars() {
        sidebar.refresh()
        TabDrag.windows.forEach { $0.side.refresh() }
    }

    /// A click on a saved server in the sidebar: no window, straight to the mount.
    /// `inner`: a folder inside the server to open after connecting (a favourite folder on a server).
    func connectSaved(_ address: String, inner: String = "") {
        guard case .success(let t) = Servers.parse(address) else { return }
        if let s = Servers.mounted(t.shown, in: sidebar.shares) { active.go(URL(fileURLWithPath: s.path + inner, isDirectory: true)); return }
        note("Підключаюся до \(t.shown)… Якщо сервер спитає пароль, macOS покаже своє вікно")
        var current: Servers.MountTask?
        current = Servers.mount(t, note: { [weak self] text in self?.note(text) }) { [weak self] outcome in
            guard let self else { return }
            let used = current?.target ?? t
            switch outcome {
            case .mounted(let p): Servers.remember(used.shown); self.openShare(p, inner: inner)
            case .handedOff: Servers.remember(used.shown)
            case .cancelled: self.note("Не підключено")
            case .failed(let why):
                self.note(why)
                let a = NSAlert()
                a.messageText = "Не вдалося підключитися до \(t.shown)"
                a.informativeText = why
                a.addButton(withTitle: "Гаразд")
                a.beginSheetModal(for: self.window)
            }
        }
    }

    /// Unmounts a share; panes that stood on it go home.
    /// Like Finder's eject: panes that stand on the folder leave it first (they hold it open), a busy folder is tried again for a few
    /// seconds, and if it stays busy the person is told who holds it and may disconnect it by force.
    func disconnect(_ s: Share, force: Bool = false) {
        let affected = allPanes.filter { $0.tab.url.path == s.path || $0.tab.url.path.hasPrefix(s.path + "/") }
        affected.forEach { $0.go(FileManager.default.homeDirectoryForCurrentUser) }
        note("Від'єдную «\(s.name)»…")
        let bridge = FTPBridge.entry(for: s.path)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var result = Servers.tryUnmount(s, force: force)
            var tries = 0
            while !force, case .busy = result, tries < 5 { usleep(800_000); tries += 1; result = Servers.tryUnmount(s, force: false) }
            // Still busy. For an FTP/SFTP folder the only thing a forced disconnect can lose is what is still being sent to the
            // server: if nothing is, there is nothing to ask about.
            var pending: Int?
            var quietForce = false
            if !force, case .busy = result, let bridge {
                pending = FTPBridge.pendingUploads(bridge)
                if pending == 0 { result = Servers.tryUnmount(s, force: true); quietForce = true }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .done:
                    Servers.afterUnmount(s)
                    self.note("«\(s.name)» від'єднано\(affected.isEmpty ? "" : ". Панель на ній перейшла в Домівку")\(quietForce ? " (диск тримали служби macOS, але на сервер уже нічого не вантажилось)" : "")")
                case .busy(let who):
                    NSSound.beep()
                    self.note("«\(s.name)» зайнята")
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "«\(s.name)» зайнята"
                    let by = who.isEmpty ? "Хтось тримає на ній відкриті файли (Spotlight і служби macOS у списку не видно)." : "Її тримають: \(who.joined(separator: ", "))."
                    if let n = pending, n > 0 {
                        a.messageText = "На «\(s.name)» ще вантажаться файли: \(n)"
                        a.informativeText = "Їх відправляють на сервер. Дочекайся кінця, і диск від'єднається сам. Примусове від'єднання обірве вантаження."
                        a.addButton(withTitle: "Дочекатися й від'єднати")
                        a.addButton(withTitle: "Від'єднати примусово")
                        a.addButton(withTitle: "Скасувати")
                        a.beginSheetModal(for: self.window) { r in
                            if r == .alertFirstButtonReturn, let bridge { self.waitForUploads(bridge, then: s) }
                            else if r == .alertSecondButtonReturn { self.disconnect(s, force: true) }
                        }
                    } else {
                        a.informativeText = "\(by) Закрий їх і спробуй ще раз або від'єднай примусово: файли, що ще не дійшли до сервера, можуть загубитися."
                        a.addButton(withTitle: "Скасувати")
                        a.addButton(withTitle: "Від'єднати примусово")
                        a.beginSheetModal(for: self.window) { r in if r == .alertSecondButtonReturn { self.disconnect(s, force: true) } }
                    }
                case .failed(let why):
                    self.note(why)
                }
                self.sidebar.reloadVolumes()
                self.refreshSidebars()
            }
        }
    }

    /// «Підключитися знову» in a pane whose FTP/SFTP server went silent: the stuck connection is taken away and a new one
    /// opens the same folder. Files still on their way to the server are never dropped without a question.
    func reconnect(_ p: Pane) {
        let path = p.tab.url.path
        guard let e = FTPBridge.entry(containing: path) else { p.load(); return }
        let inner = String(path.dropFirst(e.path.count))
        active = p
        note("Підключаюся до сервера знову…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let pending = FTPBridge.pendingUploads(e)
            DispatchQueue.main.async {
                guard let self else { return }
                guard let n = pending, n > 0 else { self.replaceConnection(e, inner: inner); return }
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = "На сервер ще не дійшли файли: \(n)"
                a.informativeText = "Якщо підключитися знову зараз, їх доведеться скопіювати ще раз."
                a.addButton(withTitle: "Зачекати")
                a.addButton(withTitle: "Підключитися знову")
                a.beginSheetModal(for: self.window) { r in if r == .alertSecondButtonReturn { self.replaceConnection(e, inner: inner) } }
            }
        }
    }

    private func replaceConnection(_ e: FTPBridge.Entry, inner: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = FTPBridge.tryUnmount(e, force: true)
            DispatchQueue.main.async {
                guard let self else { return }
                if case .failed(let why) = r { self.note(why); return }
                FTPBridge.finishUnmount(e)
                self.sidebar.reloadVolumes()
                self.connectSaved(e.address, inner: inner)
            }
        }
    }

    /// Waits (up to five minutes) until rclone has sent everything, then disconnects.
    func waitForUploads(_ e: FTPBridge.Entry, then s: Share) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = Date().addingTimeInterval(300)
            var left = FTPBridge.pendingUploads(e) ?? 0
            while left > 0, Date() < deadline {
                DispatchQueue.main.async { self?.note("Вантажу на сервер: лишилось \(left)…") }
                sleep(1)
                left = FTPBridge.pendingUploads(e) ?? 0
            }
            DispatchQueue.main.async { self?.disconnect(s, force: true) }
        }
    }

    /// Right click on a connected share in the sidebar.
    func shareMenu(for s: Share) -> NSMenu {
        let m = NSMenu()
        let url = URL(fileURLWithPath: s.path, isDirectory: true)
        m.addItem(ClosureItem(title: "Відкрити", key: "") { [weak self] in self?.active.go(url) })
        m.addItem(ClosureItem(title: "Відкрити в новій вкладці", key: "") { [weak self] in self?.active.showInNewTab(url) })
        if let remote = URL(string: s.remote), !s.remote.isEmpty {
            let address = Servers.display(remote)
            m.addItem(.separator())
            let fav = Servers.isFavorite(address)
            m.addItem(ClosureItem(title: fav ? "Прибрати з обраних серверів" : "Додати в обрані сервери", key: "") { [weak self] in
                if fav { Servers.removeFavorite(address) } else { Servers.addFavorite(address) }
                self?.refreshSidebars()
            })
            m.addItem(ClosureItem(title: "Скопіювати адресу сервера", key: "") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(address, forType: .string)
            })
        }
        m.addItem(.separator())
        m.addItem(ClosureItem(title: "Від'єднати «\(s.name)»", key: "") { [weak self] in self?.disconnect(s) })
        return m
    }

    /// Right click on a saved server that is not connected.
    func serverMenu(for address: String) -> NSMenu {
        let m = NSMenu()
        m.addItem(ClosureItem(title: "Підключити", key: "") { [weak self] in self?.connectSaved(address) })
        m.addItem(ClosureItem(title: "Скопіювати адресу сервера", key: "") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(address, forType: .string)
        })
        m.addItem(.separator())
        m.addItem(ClosureItem(title: "Прибрати з обраних серверів", key: "") { [weak self] in
            Servers.removeFavorite(address); self?.refreshSidebars()
        })
        return m
    }

    /// For the palette: «Від'єднати X» for every connected share, «Підключити X» for every saved one that is not.
    func serverActions() -> [Archive.Action] {
        let off = sidebar.shares.map { s in Archive.Action(id: "server.disconnect.\(s.path)", title: "Від'єднати \(s.name)", key: "") { [weak self] in self?.disconnect(s) } }
        let on = Servers.state.favorites.filter { Servers.mounted($0, in: sidebar.shares) == nil }.map { a in
            Archive.Action(id: "server.connect.\(Servers.key(a))", title: "Підключити \(Servers.title(a))", key: "") { [weak self] in self?.connectSaved(a) }
        }
        return on + off
    }
}

// MARK: - selftest (T33): addresses, the list, the menu. Nothing is mounted and no network is touched.

func t33Selftest(base: URL, check: (String, Bool, String) -> Void) {
    func ok(_ name: String, _ pass: Bool, _ detail: String = "") { check(name, pass, detail) }
    func target(_ s: String) -> ServerTarget? { if case .success(let t) = Servers.parse(s) { return t }; return nil }
    func fail(_ s: String) -> ServerError? { if case .failure(let e) = Servers.parse(s) { return e }; return nil }

    let a = target("192.168.1.10/Монтаж")
    ok("сервер: адреса без схеми стає smb:// і кирилиця кодується", a?.url.scheme == "smb" && a?.url.host == "192.168.1.10"
          && a?.url.absoluteString.contains("%D0%9C") == true && a?.shown == "smb://192.168.1.10/Монтаж", a?.url.absoluteString ?? "—")
    let win = target("\\\\nas\\Фото\\2026")
    ok("сервер: адреса Windows \\\\nas\\тека", win?.shown == "smb://nas/Фото/2026", win?.shown ?? "—")
    let cred = target("smb://anna:секрет@nas.local/Фото/")
    ok("сервер: пароль з адреси іде окремо й не потрапляє в збережений рядок", cred?.user == "anna" && cred?.password == "секрет"
          && cred?.shown == "smb://anna@nas.local/Фото" && cred?.url.absoluteString.contains("секрет") == false, cred?.shown ?? "—")
    let enc = target("smb://nas/%D0%9C")
    ok("сервер: уже закодована адреса не кодується вдруге", enc?.url.absoluteString == "smb://nas/%D0%9C", enc?.url.absoluteString ?? "—")
    ok("сервер: порожньо, чужа схема, без хоста — зрозумілі відмови", fail("  ") == .empty && fail("gopher://x/y") == .scheme("gopher")
          && fail("gopher://x")?.text.contains("sftp://") == true && fail("smb:///тека") == .host,
          [fail("  "), fail("gopher://x/y"), fail("smb:///тека")].map { $0.map { "\($0)" } ?? "—" }.joined(separator: ", "))
    let ftp = target("ftp://anna@nas.example.com:14149/Монтаж")
    ok("сервер: ftp і sftp приймаються, порт зберігається", ftp?.url.port == 14149 && ftp?.user == "anna" && target("sftp://h")?.url.scheme == "sftp"
       && FTPBridge.handles("ftp") && FTPBridge.handles("sftp") && !FTPBridge.handles("smb"), ftp?.shown ?? "—")
    ok("сервер: без схеми адреса — здогад (smb), зі схемою — ні", target("nas.example.com:14149")?.guessed == true && target("smb://nas")?.guessed == false
       && target("\\\\nas\\Фото")?.guessed == false && Servers.retarget(target("nas.example.com:14149")!, scheme: "ftp").url.absoluteString == "ftp://nas.example.com:14149")
    ok("сервер: що це за сервер — за першими байтами", Servers.classify(banner: Data("220 NASFTPD Turbo station 1.3.9 Server (ProFTPD)\r\n".utf8)) == "ftp"
       && Servers.classify(banner: Data("SSH-2.0-OpenSSH_9.6\r\n".utf8)) == "sftp" && Servers.classify(banner: Data("HTTP/1.1 207 Multi-Status".utf8)) == "http"
       && Servers.classify(banner: Data([0x15, 0x03, 0x01, 0x00, 0x02, 0x02, 0x46])) == "https" && Servers.classify(banner: Data([0x00, 0x00, 0x00, 0x2f])) == nil)
    ok("сервер: ключ рахує порт (два сервіси на одному хості — два сервери)", Servers.key("ftp://nas:14149/x") != Servers.key("smb://nas/x")
       && Servers.key("ftp://u@NAS:14149/X") == Servers.key("ftp://nas:14149/x/"))
    ok("сервер: порт і http(s) WebDAV проходять", target("https://dav.example.com:8443/remote.php/dav")?.url.port == 8443
          && target("NFS://10.0.0.5/export")?.url.scheme == "nfs" && target("vnc://mac.local")?.url.scheme == "vnc")
    ok("сервер: два записи однієї теки мають один ключ", Servers.key("smb://anna@NAS.local/Фото") == Servers.key("smb://nas.local/%D0%A4%D0%BE%D1%82%D0%BE/")
          && Servers.key("smb://nas/a") != Servers.key("smb://nas/b"))
    ok("сервер: назва для бічного меню", Servers.title("smb://nas.local/Монтаж") == "Монтаж · nas.local" && Servers.title("smb://nas") == "nas")

    // The list: favourites first, recents without duplicates and capped, all of it survives a restart.
    let fm = FileManager.default
    let oldFile = Servers.file
    Servers.file = base.appendingPathComponent("T33/servers.json")
    defer { Servers.file = oldFile; Servers.load() }
    Servers.load()
    Servers.save { $0 = Servers.State() }
    Servers.addFavorite("smb://nas.local/Монтаж")
    Servers.addFavorite("smb://NAS.local/монтаж")
    for i in 1...12 { Servers.remember("smb://nas.local/Тека\(i)") }
    Servers.remember("smb://nas.local/Монтаж")
    Servers.remember("smb://nas.local/Тека5")
    let rows = Servers.rows
    ok("сервер: обрані першими, повтор і ліміт недавніх", Servers.state.favorites.count == 1 && Servers.state.recent.count == Servers.recentLimit
          && rows.first?.favorite == true && rows.first?.address == "smb://nas.local/Монтаж"
          && rows.filter { $0.address.hasSuffix("/Монтаж") }.count == 1 && Servers.state.recent.first == "smb://nas.local/Тека5",
          "обраних \(Servers.state.favorites.count), недавніх \(Servers.state.recent.count)")
    let saved = Servers.state
    Servers.save { $0 = Servers.State() }
    Servers.load()
    ok("сервер: список живе в файлі", Servers.state == Servers.State() && fm.fileExists(atPath: Servers.file.path))
    Servers.save { $0 = saved }
    Servers.load()
    ok("сервер: список читається після перезапуску", Servers.state == saved)
    Servers.removeFavorite("smb://nas.local/Монтаж")
    Servers.removeRecent("smb://nas.local/Тека5")
    ok("сервер: прибирання з обраних і недавніх", Servers.state.favorites.isEmpty && !Servers.state.recent.contains("smb://nas.local/Тека5"))

    // A favourite written with a wrong guess is corrected by a connection that worked; an old file without «bridges» still reads.
    Servers.save { $0 = Servers.State(favorites: ["smb://nas.example.com:14149"]) }
    Servers.remember("ftp://anna@nas.example.com:14149")
    ok("сервер: обране з хибним smb:// виправляє вдале підключення", Servers.state.favorites == ["ftp://anna@nas.example.com:14149"], "\(Servers.state.favorites)")
    try? Data("{\"favorites\":[\"smb://a/b\"],\"recent\":[]}".utf8).write(to: Servers.file)
    Servers.load()
    ok("сервер: старий файл списку без «bridges» читається", Servers.state.favorites == ["smb://a/b"] && Servers.state.bridges.isEmpty)
    Servers.save { $0.bridges["nas.example.com-14149"] = "ftp://anna@nas.example.com:14149" }
    let inside = FTPBridge.mountsDir.path + "/nas.example.com-14149/Public/x"
    let hit = Servers.bridgeTarget(for: inside)
    ok("сервер: тека всередині FTP-сервера знає свою адресу", hit?.address == "ftp://anna@nas.example.com:14149" && hit?.inner == "/Public/x"
       && Servers.bridgeTarget(for: "/Users/x/Documents") == nil, hit.map { "\($0.address) \($0.inner)" } ?? "—")
    func sniffs(_ a: String) -> Bool { target(a).map(Servers.needsSniff) ?? false }
    ok("сервер: коли дивитись, що на порту", sniffs("nas.example.com:14149") && sniffs("smb://nas:14149/x") && sniffs("afp://nas:1234/x")
       && !sniffs("smb://nas/x") && !sniffs("smb://nas:445/x") && !sniffs("ftp://nas:21") && !sniffs("https://nas:5006") && !sniffs("nas.example.com"))
    Servers.save { $0 = Servers.State() }

    // Files on a server are recognised by the mount table: nothing there is read unless the person asks.
    let mounts = [Servers.MountLine(on: "/", type: "apfs", from: "/dev/disk3s1"), Servers.MountLine(on: "/Volumes/Фото", type: "smbfs", from: "//nas/Фото"),
                  Servers.MountLine(on: "/Users/x/mounts/nas", type: "nfs", from: "localhost:/"), Servers.MountLine(on: "/Volumes/Диск", type: "exfat", from: "/dev/disk6s1")]
    ok("сервер: який шлях лежить на сервері, а який на диску", Servers.remoteRoot(of: "/Users/x/mounts/nas/Кліпи/a.mov", in: mounts) == "/Users/x/mounts/nas"
       && Servers.remoteRoot(of: "/Volumes/Фото", in: mounts) == "/Volumes/Фото" && Servers.remoteRoot(of: "/Volumes/ФотоАрхів/a", in: mounts) == nil
       && Servers.remoteRoot(of: "/Volumes/Диск/a.mov", in: mounts) == nil && Servers.remoteRoot(of: "/Users/x/Documents", in: mounts) == nil
       && !Servers.isRemote(base.path))

    // Which mounted share is which address; busy shares explain themselves.
    let shares = [Share(name: "Монтаж", path: "/Volumes/Монтаж", remote: "smb://anna@nas.local/%D0%9C%D0%BE%D0%BD%D1%82%D0%B0%D0%B6", fs: "SMB"),
                  Share(name: "Фото", path: "/Volumes/Фото", remote: "smb://nas.local/Фото", fs: "SMB")]
    ok("сервер: яка підключена тека — яка адреса", Servers.mounted("smb://NAS.local/Монтаж", in: shares)?.name == "Монтаж"
          && Servers.mounted("smb://nas.local/Звіти", in: shares) == nil
          && Servers.share(containing: "/Volumes/Фото/2026/кліп.mov", in: shares)?.name == "Фото"
          && Servers.share(containing: "/Volumes/ФотоАрхів", in: shares) == nil)
    ok("сервер: відмови словами (пароль, нема теки, мережа)", Servers.explain(80, address: "smb://x/y").contains("пароль")
          && Servers.explain(2, address: "smb://x/y").contains("нема такої")
          && Servers.explain(65, address: "smb://x/y").contains("не відповідає") && Servers.explain(999, address: "smb://x/y").contains("999"))
    let held = base.appendingPathComponent("T33/held.txt")
    FileManager.default.createFile(atPath: held.path, contents: Data("x".utf8))
    let handle = FileHandle(forReadingAtPath: held.path)
    ok("сервер: хто тримає файли — видно за іменем програми", Servers.holders(of: held.path).contains("Rustlift"), "\(Servers.holders(of: held.path))")
    try? handle?.close()
    let ghost = Share(name: "Привид", path: base.appendingPathComponent("T33/нема").path, remote: "", fs: "")
    ok("сервер: від'єднати те, чого нема, — повідомлення, не збій", Servers.unmount(ghost)?.contains("Привид") == true)

    // A server that does not answer: the person gets the reason in seconds, not a spinner for minutes.
    func port(_ a: String) -> UInt16? { target(a).flatMap { Servers.defaultPort($0.url) } }
    ok("сервер: порт за схемою й порт із адреси", port("smb://nas/x") == 445 && port("https://dav.example.com/") == 443 && port("http://h:8080/") == 8080
       && port("afp://h/x") == 548 && port("nfs://h/export") == nil && port("ftp://h") == 21 && port("sftp://h") == 22, "\(String(describing: port("smb://nas/x")))")
    var why: String?
    var got = false
    let probeTask = Servers.MountTask()
    Servers.probe(host: "127.0.0.1", port: 1, timeout: 4, task: probeTask) { why = $0; got = true }
    let until = Date().addingTimeInterval(6)
    while !got && Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
    ok("сервер: порт, де ніхто не слухає, — відповідь одразу й словами", got && why?.contains("відмовляє") == true, why ?? "тиша")

    // The menu and the palette know the action.
    let ids = Actions.ids(Actions.buildMenu(Actions.all(nil)))
    let act = Actions.all(nil).first { $0.id == "server.connect" }
    ok("сервер: пункт у меню «Перехід» із ⌥⌘K", ids.contains("server.connect") && act?.menu == "Перехід" && act?.keyLabel == "⌥⌘K", act?.keyLabel ?? "—")
}

// MARK: - live check and snapshots (T33)

/// `Rustlift --server-mount-check <адреса>`: a real mount through the same code the window uses, a look inside,
/// the list of connected folders, and the unmount. The address must be a server that needs no password (a test one).
func serverMountCheck(_ address: String) -> Int32 {
    _ = NSApplication.shared
    // The check lives in its own folder: it must never touch the person's saved servers or their live connections.
    // (realpath: the mount table names /private/var/…, not /var/…; `resolvingSymlinksInPath` would cut the /private again)
    let tmp = FileManager.default.temporaryDirectory.path
    let realTmp = realpath(tmp, nil).map { p -> String in defer { free(p) }; return String(cString: p) } ?? tmp
    let sandbox = URL(fileURLWithPath: realTmp).appendingPathComponent("rustlift-t33-check-\(getpid())")
    try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    Servers.file = sandbox.appendingPathComponent("servers.json"); Servers.load()
    FTPBridge.support = sandbox; FTPBridge.cachesRoot = sandbox.appendingPathComponent("vfs"); FTPBridge.load()
    defer {
        FTPBridge.shutdown()
        if ProcessInfo.processInfo.environment["RUSTLIFT_KEEP_SANDBOX"] == nil { try? FileManager.default.removeItem(at: sandbox) } else { print("тека перевірки: \(sandbox.path)") }
    }
    guard case .success(let t) = Servers.parse(address) else { print("FAIL адресу не розібрано"); return 1 }
    var outcome: MountOutcome?
    // A test server only: the login comes from the environment, no window is shown (also when the scheme is found out on the way).
    FTPBridge.ask = { _, _, _, user in
        FTPCredentials(user: user.isEmpty ? "t" : user, password: ProcessInfo.processInfo.environment["RUSTLIFT_TEST_PASSWORD"] ?? "", remember: false)
    }
    let ui = !CommandLine.arguments.contains("--no-ui")
    let guest = CommandLine.arguments.contains("--guest")
    _ = Servers.mount(t, allowUI: ui, guest: guest) { outcome = $0 }
    let deadline = Date().addingTimeInterval(45)
    while outcome == nil && Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
    guard case .mounted(let path)? = outcome else { print("FAIL підключення: \(outcome.map { "\($0)" } ?? "не дочекався відповіді")"); return 1 }
    var failed = 0
    func say(_ ok: Bool, _ text: String) { print("\(ok ? "OK  " : "FAIL") \(text)"); if !ok { failed += 1 } }
    say(true, "підключено: \(path)")
    // The system lists a fresh mount a moment after it reports it (the app hears the mount notice and redraws then).
    var list = Servers.shares()
    let listDeadline = Date().addingTimeInterval(5)
    while !list.contains(where: { $0.path == path }) && Date() < listDeadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        list = Servers.shares()
    }
    let share = list.first { $0.path == path }
    say(share != nil, "у списку підключених: \(share.map { "\($0.name) · \($0.remote)" } ?? "нема; є: \(list.map(\.path)), шукали \(path.debugDescription)")")
    say(share.flatMap { Servers.mounted(t.shown, in: [$0]) } != nil, "адреса \(t.shown) впізнана як ця тека")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    say(!names.isEmpty, "вміст читається: \(names.sorted().joined(separator: ", "))")
    // A second connect to the same address must not break: either the same folder or «вже підключена».
    var again: MountOutcome?
    _ = Servers.mount(t, allowUI: ui, guest: guest) { again = $0 }
    let d2 = Date().addingTimeInterval(30)
    while again == nil && Date() < d2 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1)) }
    if case .mounted(let p2)? = again { say(p2 == path, "повторне підключення веде в ту саму теку") } else { say(false, "повторне підключення: \(again.map { "\($0)" } ?? "тиша")") }
    if let share {
        // A busy folder is not unmounted, and the answer names who holds it: stand in it, try, step out.
        FileManager.default.changeCurrentDirectoryPath(share.path)
        let busy = Servers.tryUnmount(share, force: false)
        FileManager.default.changeCurrentDirectoryPath("/")
        if case .busy(let who) = busy { say(who.contains("Rustlift"), "зайняту теку не від'єднує й називає, хто її тримає: \(who.joined(separator: ", "))") }
        else { say(false, "зайняту теку не мало бути видно від'єднаною: \(busy)") }
        let bridged = FTPBridge.entry(for: share.path)
        if let bridged {
            say(FTPBridge.pendingUploads(bridged) == 0, "черга вантажень на сервер порожня, коли нічого не пишемо")
            // A file written into the folder waits a few seconds in rclone's queue, then goes to the server.
            let up = URL(fileURLWithPath: share.path).appendingPathComponent("rustlift-check-upload.txt")
            try? "x".write(to: up, atomically: false, encoding: .utf8)
            let queued = FTPBridge.pendingUploads(bridged) ?? -1
            say(queued >= 1, "записаний файл стоїть у черзі вантажень: \(queued)")
            var left = queued
            let drain = Date().addingTimeInterval(20)
            while left != 0, Date() < drain { sleep(1); left = FTPBridge.pendingUploads(bridged) ?? -1 }
            say(left == 0, "черга спорожніла: файл дійшов на сервер")
            try? FileManager.default.removeItem(at: up)
            sleep(6)
            browseCheck(bridged, say: say)
        }
        let why = Servers.unmount(share)
        if let bridged {
            say(!FileManager.default.fileExists(atPath: bridged.path) && !FileManager.default.fileExists(atPath: bridged.cache) && kill(bridged.pid, 0) != 0,
                "rclone зупинено, тека підключення й кеш прибрані")
        }
        say(why == nil, "від'єднано\(why.map { ": \($0)" } ?? "")")
        say(!Servers.shares().contains { $0.path == path }, "після від'єднання зі списку зникла")
    }
    print(failed == 0 ? "server-mount-check: усе гаразд" : "server-mount-check: помилок \(failed)")
    return failed == 0 ? 0 : 1
}

/// A pane walking over a server: media files are left alone, a new file shows after «Оновити теку», and a server that goes
/// silent (rclone stopped with SIGSTOP) never holds the main thread.
private func browseCheck(_ e: FTPBridge.Entry, say: (Bool, String) -> Void) {
    func spin(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }
    func took(_ work: () -> Void) -> Double { let t = Date(); work(); return Date().timeIntervalSince(t) }
    let root = URL(fileURLWithPath: e.path, isDirectory: true)
    let pane = Pane(start: root)
    pane.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
    pane.load()
    spin(10) { !pane.skeletonShown && !pane.entries.isEmpty }
    say(pane.remote && !pane.entries.isEmpty, "панель показує теку сервера: \(pane.entries.count)")
    let folders = pane.entries.filter(\.is_dir).map(\.url)
    let clips = pane.entries.filter(Media.probeable).count
    pane.setMode(.media)
    spin(3)
    say(pane.media.isEmpty && Thumbs.shared.strip(pane.entries.first?.path ?? "", duration: 5, update: {}).allSatisfy { $0 == nil },
        "медіафайли на сервері (\(clips)) самі не читаються")
    for f in folders {
        pane.go(f)
        spin(10) { !pane.skeletonShown }
        say(pane.tab.url.path == f.path && pane.emptyText.isEmpty || pane.emptyText == "Порожньо", "тека «\(f.lastPathComponent)» відкрилась: \(pane.entries.count) \(pane.emptyText)")
    }
    // A file that appears on the server by itself (the validator tells where the server keeps its files).
    if let dir = ProcessInfo.processInfo.environment["RUSTLIFT_TEST_SERVER_DIR"] {
        pane.go(root)
        spin(10) { !pane.skeletonShown }
        let fresh = URL(fileURLWithPath: dir).appendingPathComponent("rustlift-check-new.txt")
        try? "x".write(to: fresh, atomically: false, encoding: .utf8)
        spin(2)
        pane.refreshFolder()
        spin(8) { pane.entries.contains { $0.name == fresh.lastPathComponent } }
        say(pane.entries.contains { $0.name == fresh.lastPathComponent }, "«Оновити теку» показує новий файл із сервера")
        try? FileManager.default.removeItem(at: fresh)
    }
    guard let first = folders.first else { return }   // a connection to a folder without folders: nothing to walk
    let usual = Pane.silentServer
    Pane.silentServer = 2
    defer { Pane.silentServer = usual }
    FTPBridge.forget(e, folder: first.path)
    sleep(2)
    kill(e.pid, SIGSTOP)
    let worst = [took { pane.go(first) }, took { pane.up() }, took { pane.go(first) }, took { pane.sortBy("size", ascending: false) },
                 took { _ = Servers.shares() }].max() ?? 9
    say(worst < 0.6, "сервер мовчить, а вікно не чекає: найдовше \(Int(worst * 1000)) мс")
    let wait = took { spin(4) { !pane.skeletonShown && !pane.emptyText.isEmpty } }
    say(pane.emptyText.contains("не відповідає") && !pane.accessButton.isHidden && pane.accessButton.title == "Підключитися знову",
        "панель каже про це сама через \(Int(wait)) с і дає кнопку: «\(pane.emptyText)»")
    kill(e.pid, SIGCONT)
    spin(15) { pane.emptyText.isEmpty }
    say(!pane.skeletonShown && (pane.emptyText.isEmpty || pane.emptyText == "Порожньо"), "сервер ожив — тека показалась сама: \(pane.entries.count)")
    pane.go(FileManager.default.temporaryDirectory)
    spin(1)
}

/// `Rustlift --snapshot-t33 <префікс>`: the window and the sidebar section as pictures, with made-up servers.
func t33Snapshot(prefix: String) {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("rustlift-t33snap-\(getpid())")
    defer { try? fm.removeItem(at: base) }
    try? fm.createDirectory(at: base, withIntermediateDirectories: true)
    _ = NSApplication.shared
    Prefs.load(base.appendingPathComponent("settings.json").path)
    NSApp.appearance = NSAppearance(named: .darkAqua)
    T.reload()
    Servers.file = base.appendingPathComponent("servers.json")
    Servers.load()
    Servers.save { $0 = Servers.State(favorites: ["smb://nas.local/Монтаж", "smb://192.168.1.10/Архів", "https://cloud.example.com/remote.php/dav/files/anna"],
                                      recent: ["smb://studio.local/Рендери", "nfs://10.0.0.5/export/media"]) }
    func png(_ v: NSView, _ out: String) {
        v.layoutSubtreeIfNeeded(); v.displayIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    }
    let w = ServerWindow()
    w.window.appearance = NSAppearance(named: .darkAqua)
    w.reload()
    w.field.stringValue = "smb://nas.local/Монтаж"
    w.window.contentView?.layoutSubtreeIfNeeded()
    if let v = w.window.contentView { png(v, "\(prefix)-window.png") }
    w.field.stringValue = "ftp://nas.local/Монтаж"
    w.connect()
    if let v = w.window.contentView { png(v, "\(prefix)-error.png") }

    let side = Sidebar(frame: NSRect(x: 0, y: 0, width: 250, height: 760))
    side.showShares([Share(name: "Монтаж", path: "/Volumes/Монтаж", remote: "smb://nas.local/%D0%9C%D0%BE%D0%BD%D1%82%D0%B0%D0%B6", fs: "SMB"),
                     Share(name: "studio", path: "/Volumes/studio", remote: "smb://studio.local/studio", fs: "SMB")])
    let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
    host.appearance = NSAppearance(named: .darkAqua)
    host.contentView = side
    png(side, "\(prefix)-sidebar.png")
}

/// `Rustlift --server-sniff host:port`: only listens to what the server says first (no login, nothing is sent but, for a
/// silent server, one plain HTTP request) and prints what Rustlift takes it for.
func serverSniffCheck(_ hostPort: String) -> Int32 {
    _ = NSApplication.shared
    guard case .success(let t) = Servers.parse(hostPort), let host = t.url.host, let port = t.url.port.flatMap({ UInt16(exactly: $0) }) else {
        print("FAIL потрібна адреса з портом, наприклад nas.local:14149"); return 1
    }
    var found: String??
    Servers.sniff(host: host, port: port, task: Servers.MountTask()) { found = .some($0) }
    let deadline = Date().addingTimeInterval(15)
    while found == nil && Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
    guard let result = found else { print("FAIL нема відповіді за 15 с"); return 1 }
    print("OK   \(host):\(port) — \(result.map { "\(Servers.kind($0)) (\($0)://)" } ?? "невідомо, лишається здогад smb://")")
    return 0
}

// Jobs that wait for a disk (T9): the queue in the sidebar, start on connect, macOS notification.
import AppKit
import UserNotifications

struct PLoc: Codable { var vol: String; var volume: String; var mount: String; var rel: String }
struct PItem: Codable { var loc: PLoc; var name: String; var is_dir: Bool; var size: UInt64?; var mtime: Int64?; var files: UInt64?; var unknown: Bool? }
struct PNeed: Codable { var key: String; var name: String }
struct PTask: Codable {
    var id: UInt64
    var kind: String
    var srcs: [PItem]
    var dest: PLoc
    var state: String
    var note: String
    var created: Int64
    var job: UInt64
    var files: UInt64
    var bytes: UInt64
    var needs: [PNeed]
    var missing: [String]
}
struct PStarted: Decodable { let task: UInt64; let job: UInt64; let kind: String; let dest: String }
struct PNotice: Decodable { let volume: String; let files: UInt64; let bytes: UInt64; let copied: Bool; let moved: Bool; let problems: UInt64 }
struct PPoll: Decodable { let tasks: [PTask]; let started: [PStarted]; let notices: [PNotice] }
struct PAdded: Decodable { let now: [String]; let task: PTask? }

extension Core {
    static let pendingFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Rustlift/pending.json").path

    private static func json<T: Encodable>(_ v: T) -> String { String(data: (try? JSONEncoder().encode(v)) ?? Data("[]".utf8), encoding: .utf8)! }

    static func pendingOpen(_ file: String) -> [PTask] { (try? callPublic(rl_pending_open(file), [PTask].self)) ?? [] }
    static func pendingAdd(_ kind: Kind, _ srcs: [String], to dest: String, volumes: [Volume]) throws -> PAdded {
        try callPublic(rl_pending_add(kind.rawValue, json(srcs), dest, json(volumes)), PAdded.self)
    }
    static func pendingPoll(_ volumes: [Volume]) throws -> PPoll { try callPublic(rl_pending_poll(json(volumes)), PPoll.self) }
    static func pendingCancel(_ id: UInt64) { _ = try? callPublic(rl_pending_cancel(id), Bool.self) }
    static func pendingRetry(_ id: UInt64, volumes: [Volume]) throws -> PTask { try callPublic(rl_pending_retry(id, json(volumes)), PTask.self) }
    static func pendingRetarget(_ id: UInt64, to dest: String, volumes: [Volume]) throws -> PTask {
        try callPublic(rl_pending_retarget(id, dest, json(volumes)), PTask.self)
    }
}

/// "1 файл", "3 файли", "12 файлів".
func filesWord(_ n: UInt64) -> String {
    let d = n % 10, h = n % 100
    let w = d == 1 && h != 11 ? "файл" : (2...4).contains(d) && !(12...14).contains(h) ? "файли" : "файлів"
    return "\(T.num(Int(n))) \(w)"
}

final class PendingController: NSObject, UNUserNotificationCenterDelegate {
    weak var app: AppDelegate?
    private(set) var tasks: [PTask] = []
    var volumes: () -> [Volume] = { [] }
    var onChange: (() -> Void)?
    /// A queued job became a normal running job: show its progress like any other.
    var onStarted: ((PStarted) -> Void)?
    private var timer: Timer?
    private var opened = false

    func open() {
        tasks = Core.pendingOpen(Core.pendingFile)
        opened = true
        if !tasks.isEmpty { askNotifications() }
        poll()
    }

    /// «Чекає диск» switched off (T15): no polling; the queue stays in its file until switched on again.
    func pause() {
        opened = false
        timer?.invalidate(); timer = nil
        onChange?()
    }

    var isRunning: Bool { opened }

    /// Splits a transfer: returns what runs now; the rest goes into the queue.
    func split(_ kind: Core.Kind, _ srcs: [URL], to dir: URL) -> [URL] {
        guard opened, let a = try? Core.pendingAdd(kind, srcs.map(\.path), to: dir.path, volumes: volumes()) else { return srcs }
        if let t = a.task {
            tasks.append(t)
            askNotifications()
            onChange?()
            let verb = kind == .copy ? "скопіюю" : "перенесу"
            app?.say("Чекає \(t.missing.joined(separator: ", ")): \(filesWord(t.files)) \(verb), щойно диск підключать", T.accent)
        }
        return a.now.map { URL(fileURLWithPath: $0) }
    }

    func poll() {
        guard opened, let r = try? Core.pendingPoll(volumes()) else { return }
        tasks = r.tasks
        r.started.forEach { onStarted?($0) }
        r.notices.forEach(notify)
        onChange?()
        let running = tasks.contains { $0.state == "running" }
        if running, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
        } else if !running {
            timer?.invalidate(); timer = nil
        }
    }

    /// Jobs waiting for this disk (by registry key).
    func waiting(for key: String) -> Int {
        tasks.filter { t in t.state != "running" && t.needs.contains { $0.key == key } }.count
    }

    // MARK: sidebar rows

    static func title(_ t: PTask) -> String {
        let what = t.srcs.count == 1 ? t.srcs[0].name : filesWord(t.files)
        let to = t.dest.vol.isEmpty ? URL(fileURLWithPath: t.dest.rel).lastPathComponent : t.dest.volume
        return "\(what) → \(to)"
    }

    static func badge(_ t: PTask) -> (icon: String, text: String) {
        switch t.state {
        case "running": return ("arrow.triangle.2.circlepath", "йде")
        case "attention": return ("exclamationmark.triangle", "увага")
        default: return ("clock", "чекає")
        }
    }

    static func shown(_ l: PLoc) -> String {
        if l.vol.isEmpty { return l.rel.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~") }
        return l.rel.isEmpty ? l.mount : (l.mount as NSString).appendingPathComponent(l.rel)
    }

    static func tip(_ t: PTask) -> String {
        var s = (t.kind == "move" ? "Перенесення" : "Копіювання") + ": \(filesWord(t.files))"
        if t.bytes > 0 { s += ", \(T.size(t.bytes))" }
        s += "\nЗвідки: " + t.srcs.prefix(3).map { shown($0.loc) }.joined(separator: "\n        ")
        if t.srcs.count > 3 { s += "\n        …і ще \(t.srcs.count - 3)" }
        s += "\nКуди: \(shown(t.dest))"
        if !t.missing.isEmpty { s += "\nЧекає диск: \(t.missing.joined(separator: ", "))" }
        if t.state == "attention" { s += "\nПотребує уваги: \(t.note)" }
        return s + "\nПравий клік — скасувати, змінити ціль"
    }

    func click(_ t: PTask) {
        if t.state == "attention" {
            app?.showInfo("Завдання потребує уваги", t.note + "\n\nНічого не перезаписано. «Повторити» — прийняти джерело як є зараз; «Скасувати» — прибрати з черги.")
        } else {
            app?.showInfo(Self.title(t), Self.tip(t).components(separatedBy: "\nПравий клік").first ?? "")
        }
    }

    func menu(for t: PTask) -> NSMenu {
        let m = NSMenu()
        let running = t.state == "running"
        if t.state == "attention" { m.addItem(MenuAction("Повторити") { [weak self] in self?.retry(t) }) }
        let pick = MenuAction("Змінити ціль: вибрати теку…") { [weak self] in self?.pickTarget(t) }
        let type = MenuAction("Змінити ціль: вписати шлях (можна на відключеному диску)…") { [weak self] in self?.typeTarget(t) }
        pick.isEnabled = !running; type.isEnabled = !running
        m.addItem(pick); m.addItem(type)
        if let p = resolve(t.srcs.first?.loc), FileManager.default.fileExists(atPath: p) {
            m.addItem(MenuAction("Показати джерело") { [weak self] in self?.app?.reveal(URL(fileURLWithPath: p)) })
        }
        m.addItem(.separator())
        m.addItem(MenuAction(running ? "Зупинити й прибрати з черги" : "Скасувати (файли не чіпаються)") { [weak self] in self?.cancel(t) })
        return m
    }

    private func resolve(_ l: PLoc?) -> String? {
        guard let l else { return nil }
        if l.vol.isEmpty { return l.rel }
        guard let v = volumes().first(where: { $0.online && ($0.uuid.isEmpty ? "name:\($0.name)" : $0.uuid) == l.vol }) else { return nil }
        return l.rel.isEmpty ? v.path : (v.path as NSString).appendingPathComponent(l.rel)
    }

    private func cancel(_ t: PTask) { Core.pendingCancel(t.id); poll() }

    private func retry(_ t: PTask) {
        do { _ = try Core.pendingRetry(t.id, volumes: volumes()); poll() } catch { app?.showError(error.localizedDescription) }
    }

    private func retarget(_ t: PTask, _ path: String) {
        do { _ = try Core.pendingRetarget(t.id, to: path, volumes: volumes()); poll() } catch { app?.showError(error.localizedDescription) }
    }

    private func pickTarget(_ t: PTask) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Сюди"
        p.message = "Нова ціль для «\(Self.title(t))»"
        if let w = app?.window {
            p.beginSheetModal(for: w) { [weak self] r in if r == .OK, let u = p.url { self?.retarget(t, u.path) } }
        }
    }

    private func typeTarget(_ t: PTask) {
        let a = NSAlert()
        a.messageText = "Нова ціль"
        a.informativeText = "Повний шлях до теки. Можна на відключеному диску (наприклад, /Volumes/Диск/Проєкти): завдання дочекається його. Якщо теки нема — її створять."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        f.stringValue = Self.shown(t.dest).replacingOccurrences(of: "~", with: FileManager.default.homeDirectoryForCurrentUser.path)
        a.accessoryView = f
        a.addButton(withTitle: "Змінити")
        a.addButton(withTitle: "Скасувати")
        guard let w = app?.window else { return }
        a.beginSheetModal(for: w) { [weak self] r in
            let path = f.stringValue.trimmingCharacters(in: .whitespaces)
            if r == .alertFirstButtonReturn, path.hasPrefix("/") { self?.retarget(t, path) }
        }
        a.window.initialFirstResponder = f
    }

    // MARK: notifications

    static func text(_ n: PNotice) -> (title: String, body: String) {
        let verb = n.copied && n.moved ? "докопіював і переніс" : n.moved ? "переніс" : "докопіював"
        var body = n.files > 0 ? "\(n.volume) підключено — \(verb) \(filesWord(n.files))" : "\(n.volume) підключено"
        if n.bytes > 0 { body += " (\(T.size(n.bytes)))" }
        if n.problems > 0 { body += n.files > 0 ? ", " : " — " ; body += "\(n.problems) \(n.problems == 1 ? "завдання потребує" : "завдання потребують") уваги" }
        return ("Rustlift", body)
    }

    private func askNotifications() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(_ n: PNotice) {
        let (title, body) = Self.text(n)
        app?.say(body, n.problems > 0 ? T.bad : T.ok)
        guard Bundle.main.bundleIdentifier != nil else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "pending-\(UUID().uuidString)", content: c, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

/// NSMenuItem with a closure.
final class MenuAction: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// `--selftest`: a job onto an unplugged test "disk" waits, then runs when the disk shows up.
func pendingSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let disk = base.appendingPathComponent("Volumes/ТЕСТ-ДИСК")
    let src = base.appendingPathComponent("чекає.txt")
    fm.createFile(atPath: src.path, contents: Data(repeating: 3, count: 4096))
    _ = Core.pendingOpen(base.appendingPathComponent("pending.json").path)
    let mac = Volume(uuid: "MAC", name: "Mac", path: base.path, total: 0, free: 0, fs: "APFS", removable: false, online: true, last_seen: 0)
    var stick = Volume(uuid: "SELFTEST-STICK", name: "ТЕСТ-ДИСК", path: disk.path, total: 0, free: 0, fs: "ExFAT", removable: true, online: false, last_seen: 0)
    let added = try? Core.pendingAdd(.copy, [src.path], to: disk.path, volumes: [mac, stick])
    let queued = added?.task?.missing == ["ТЕСТ-ДИСК"] && added?.now.isEmpty == true
    try? fm.createDirectory(at: disk, withIntermediateDirectories: true)
    stick.online = true
    var notices: [PNotice] = []
    let until = Date().addingTimeInterval(10)
    var p = try? Core.pendingPoll([mac, stick])
    notices += p?.notices ?? []
    while notices.isEmpty, Date() < until { usleep(20_000); p = try? Core.pendingPoll([mac, stick]); notices += p?.notices ?? [] }
    let copied = (try? fm.attributesOfItem(atPath: disk.appendingPathComponent("чекає.txt").path)[.size] as? Int) ?? 0
    let text = notices.first.map { PendingController.text($0).body } ?? "—"
    check("чекає диск: черга через міст", queued && copied == 4096 && p?.tasks.isEmpty == true && text.contains("докопіював 1 файл"), text)
}

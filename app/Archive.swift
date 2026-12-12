// Archives (T16): «Стиснути в zip», «Розпакувати сюди», an archive opened in the pane as a folder, the password
// sheet, dragging things out of an archive. The work is a core job (archive.rs): status bar, cancel and ⌘Z as usual.
// Every action is registered in `Archive.actions(for:in:)`, so the context menu and the ⌘K palette (T17) share it.
import AppKit
import UniformTypeIdentifiers

struct ArcSplit: Decodable { let archive: String; let inner: String }
private struct ArcKind: Decodable { let archive: Bool; let first: String; let default_name: String }

struct ArcExtract: Codable {
    var archive: String
    var items: [String] = []
    var dest: String = ""
    var password: String? = nil
}

private struct ArcCompress: Codable { let paths: [String]; let format: String; let name: String; var password: String? = nil }

extension Core {
    private static func json<T: Encodable>(_ v: T) -> String { String(data: (try? JSONEncoder().encode(v)) ?? Data("{}".utf8), encoding: .utf8)! }

    /// A path that runs through an archive file ("…/a.zip/Тека") → its archive and inner part; nil for ordinary paths.
    static func archiveSplit(_ path: String) -> ArcSplit? { try? callPublic(rl_archive_split(path), ArcSplit.self) }

    static func isArchive(_ path: String) -> Bool { (try? callPublic(rl_archive_kind(path), ArcKind.self))?.archive ?? false }

    static func archiveDir(_ path: String, password: String?, hidden: Bool) throws -> Listing {
        try callPublic(rl_archive_dir(path, password ?? "", hidden), Listing.self)
    }

    static func archiveExtract(_ o: ArcExtract) throws -> UInt64 { try callPublic(rl_archive_extract(json(o)), UInt64.self) }

    static func archiveCompress(_ paths: [String], format: String, name: String, password: String? = nil) throws -> UInt64 {
        try callPublic(rl_archive_compress(json(ArcCompress(paths: paths, format: format, name: name, password: password))), UInt64.self)
    }

    static func archiveDefaultName(_ paths: [String]) -> String {
        (try? callPublic(rl_archive_default_name(json(paths)), String.self)) ?? "Архів"
    }

    /// One inner item extracted into a private temporary folder (Quick Look, open).
    static func archivePeek(_ archive: String, _ inner: String, password: String?) throws -> String {
        try callPublic(rl_archive_peek(json(ArcExtract(archive: archive, items: [inner], password: password))), String.self)
    }
}

enum Archive {
    static let needPassword = "need-password"
    static let wrongPassword = "wrong-password"

    /// Passwords typed during this run, by archive path. Memory only: never written anywhere, gone on quit.
    static var passwords: [String: String] = [:]
    /// Extraction jobs by id, so a job that stopped for a password can be asked again and restarted.
    static var running: [UInt64: ArcExtract] = [:]
    /// Job id → «Стискання» / «Розпакування» for the status bar.
    static var verbs: [UInt64: String] = [:]

    struct Action {
        let id: String
        let title: String
        let key: String          // shown next to the title (palette), "" when none
        let run: () -> Void
    }

    private static var app: AppDelegate? { NSApp.delegate as? AppDelegate }

    /// Archive actions for the selection in a pane. The context menu shows them; the ⌘K palette (T17) can list them.
    static func actions(for urls: [URL], in pane: Pane) -> [Action] {
        guard !urls.isEmpty else { return [] }
        if let inside = pane.archive {
            let inner = urls.map { innerPath($0.path, of: inside.archive) }
            return [
                Action(id: "archive.extractHere", title: "Витягти поруч з архівом", key: "") {
                    extract(ArcExtract(archive: inside.archive, items: inner, dest: (inside.archive as NSString).deletingLastPathComponent))
                },
                Action(id: "archive.extractOther", title: "Витягти в іншу панель", key: "F5") {
                    guard let other = app?.otherPane(of: pane), other.archive == nil else { NSSound.beep(); return }
                    extract(ArcExtract(archive: inside.archive, items: inner, dest: other.tab.url.path))
                },
            ]
        }
        var out: [Action] = []
        let archives = urls.filter { !$0.hasDirectoryPath && Core.isArchive($0.path) }
        if !archives.isEmpty, archives.count == urls.count {
            out.append(Action(id: "archive.extract", title: archives.count == 1 ? "Розпакувати сюди" : "Розпакувати сюди (\(archives.count))", key: "") {
                for a in archives { extract(ArcExtract(archive: a.path)) }
            })
            if archives.count == 1 {
                out.append(Action(id: "archive.browse", title: "Відкрити як теку", key: "⌘↓") { pane.go(archives[0]) })
            }
        }
        out.append(Action(id: "archive.zip", title: "Стиснути в zip", key: "") { compress(urls, format: "zip", window: pane.window) })
        out.append(Action(id: "archive.7z", title: "Стиснути в 7z", key: "") { compress(urls, format: "7z", window: pane.window) })
        out.append(Action(id: "archive.encrypt", title: "Стиснути з паролем…", key: "") { compressWithPassword(urls, window: pane.window) })
        return out
    }

    /// T20: one «Стиснути в zip» line, no format to choose (zip opens everywhere); 7z stays in the ⌘K palette.
    static func menuItems(for urls: [URL], in pane: Pane) -> [NSMenuItem] {
        actions(for: urls, in: pane).filter { $0.id != "archive.7z" }.map { a in
            let i = keyedItem(a.title, a.key, action: a.run)
            i.identifier = NSUserInterfaceItemIdentifier(a.id)
            return i
        }
    }

    static func innerPath(_ path: String, of archive: String) -> String {
        path.hasPrefix(archive + "/") ? String(path.dropFirst(archive.count + 1)) : path
    }

    // MARK: compress

    /// One item → starts at once ("тека.zip"); several → asks for a name first ("Архів 2026-12-05", Enter — agree).
    static func compress(_ urls: [URL], format: String, window: NSWindow?) {
        let paths = urls.map(\.path)
        let start: (String) -> Void = { name in
            guard let first = urls.first else { return }
            do {
                let id = try Core.archiveCompress(paths, format: format, name: name)
                verbs[id] = "Стискання"
                app?.track(id, .archive, first.deletingLastPathComponent())
            } catch { app?.showError(error.localizedDescription) }
        }
        if urls.count > 1, let window {
            askName(title: "Назва архіву", initial: Core.archiveDefaultName(paths) + ".\(format)", in: window) { start($0) }
        } else {
            start("")
        }
    }

    /// «Стиснути з паролем…»: always 7z (AES-256, file names hidden too) — Finder opens neither kind of encrypted zip,
    /// and 7z takes any password, Ukrainian included. The password goes to the core once and is not kept.
    static func compressWithPassword(_ urls: [URL], window: NSWindow?) {
        guard let first = urls.first, let window else { return }
        let a = NSAlert()
        a.messageText = "Стиснути з паролем"
        a.informativeText = "Вийде архів 7z із шифруванням AES-256, назви файлів теж сховані. Відкриється в Rustlift, The Unarchiver, Keka; Finder такі не відкриває. Пароль ніде не зберігається — загубиш його, файли не повернути."
        a.addButton(withTitle: "Стиснути")
        a.addButton(withTitle: "Скасувати")
        let pw = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        pw.placeholderString = "Пароль"
        let again = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        again.placeholderString = "Пароль ще раз"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        box.addSubview(pw); box.addSubview(again)
        a.accessoryView = box
        a.window.initialFirstResponder = pw
        a.beginSheetModal(for: window) { r in
            let v = pw.stringValue, v2 = again.stringValue
            pw.stringValue = ""; again.stringValue = ""
            guard r == .alertFirstButtonReturn else { return }
            guard !v.isEmpty, v == v2 else { app?.showError(v.isEmpty ? "Пароль порожній" : "Паролі не збіглися — спробуй ще раз"); return }
            let paths = urls.map(\.path)
            do {
                let id = try Core.archiveCompress(paths, format: "7z", name: urls.count > 1 ? Core.archiveDefaultName(paths) : "", password: v)
                verbs[id] = "Стискання з паролем"
                app?.track(id, .archive, first.deletingLastPathComponent())
            } catch { app?.showError(error.localizedDescription) }
        }
    }

    // MARK: extract

    static func extract(_ o: ArcExtract) {
        var o = o
        if o.password == nil { o.password = passwords[o.archive] }
        do {
            let id = try Core.archiveExtract(o)
            running[id] = o
            verbs[id] = o.items.isEmpty ? "Розпакування" : "Витягання"
            let dest = o.dest.isEmpty ? (o.archive as NSString).deletingLastPathComponent : o.dest
            app?.track(id, .archive, URL(fileURLWithPath: dest))
        } catch { app?.showError(error.localizedDescription) }
    }

    /// A finished archive job: true when it stopped for a password and the sheet took over (no error alert then).
    static func finished(_ id: UInt64, error: String?) -> Bool {
        verbs[id] = nil
        guard let o = running.removeValue(forKey: id) else { return false }
        guard error == needPassword || error == wrongPassword, let w = app?.window else { return false }
        askPassword(for: o.archive, wrong: error == wrongPassword && o.password != nil, in: w) { pw in
            var again = o
            again.password = pw
            passwords[o.archive] = pw
            extract(again)
        }
        return true
    }

    /// The password sheet (`NSSecureTextField`). The text goes straight to the core and stays only in memory.
    static func askPassword(for archive: String, wrong: Bool, in window: NSWindow, done: @escaping (String) -> Void) {
        let a = NSAlert()
        a.messageText = wrong ? "Пароль не підійшов" : "Архів під паролем"
        a.informativeText = "«\((archive as NSString).lastPathComponent)». Пароль ніде не зберігається — лише поки Rustlift відкритий."
        a.addButton(withTitle: "Відкрити")
        a.addButton(withTitle: "Скасувати")
        let f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        f.placeholderString = "Пароль"
        a.accessoryView = f
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: window) { r in
            let v = f.stringValue
            f.stringValue = ""
            if r == .alertFirstButtonReturn, !v.isEmpty { done(v) }
        }
    }

    // MARK: inside an archive

    /// An inner file extracted into a temporary folder (for Quick Look and opening); nil when it needs a password.
    static func peek(_ e: Entry, in archive: String) -> URL? {
        let inner = innerPath(e.path, of: archive)
        return (try? Core.archivePeek(archive, inner, password: passwords[archive])).map { URL(fileURLWithPath: $0) }
    }

    static func open(_ e: Entry, in archive: String) {
        let inner = innerPath(e.path, of: archive)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Core.archivePeek(archive, inner, password: passwords[archive]) }
            DispatchQueue.main.async {
                switch r {
                case .success(let p): NSWorkspace.shared.open(URL(fileURLWithPath: p))
                case .failure(let err):
                    let msg = err.localizedDescription
                    if msg == needPassword || msg == wrongPassword, let w = app?.window {
                        askPassword(for: archive, wrong: msg == wrongPassword, in: w) { pw in passwords[archive] = pw; Archive.open(e, in: archive) }
                    } else { app?.showError(msg) }
                }
            }
        }
    }

    static func icon(for e: Entry) -> NSImage {
        if e.is_dir { return NSWorkspace.shared.icon(for: .folder) }
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: e.ext) ?? .data)
    }

    /// What the pane says when something can't be done inside an archive.
    static let readOnly = "Усередині архіву можна лише дивитися й витягати. Щоб змінити — спершу розпакуйте."
}

/// Dragging out of an archive: Finder gets a file promise (extracted when dropped); our own panes read the
/// private type and start an ordinary extraction job into the folder they were dropped on.
final class ArchiveDrag: NSFilePromiseProvider {
    static let type = NSPasteboard.PasteboardType("ua.slava.rustlift.archive-items")
    struct Payload: Codable { let archive: String; let inner: String }
    let payload: Payload

    init(archive: String, entry: Entry, delegate: NSFilePromiseProviderDelegate) {
        payload = Payload(archive: archive, inner: Archive.innerPath(entry.path, of: archive))
        let type = e2type(entry)
        super.init()
        self.fileType = type
        self.delegate = delegate
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [Self.type]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == Self.type { return try? JSONEncoder().encode(payload) }
        return super.pasteboardPropertyList(forType: type)
    }

    static func read(_ pb: NSPasteboard) -> [Payload] {
        (pb.pasteboardItems ?? []).compactMap { $0.data(forType: type) }.compactMap { try? JSONDecoder().decode(Payload.self, from: $0) }
    }
}

private func e2type(_ e: Entry) -> String {
    e.is_dir ? UTType.folder.identifier : (UTType(filenameExtension: e.ext) ?? .data).identifier
}

/// Extracts a promised item for Finder into the folder it was dropped in.
final class ArchivePromises: NSObject, NSFilePromiseProviderDelegate {
    static let shared = ArchivePromises()
    let queue: OperationQueue = { let q = OperationQueue(); q.qualityOfService = .userInitiated; return q }()

    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        ((p as? ArchiveDrag)?.payload.inner as NSString?)?.lastPathComponent ?? "файл"
    }

    func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let d = p as? ArchiveDrag else { completionHandler(CoreError.failed("нема що витягати")); return }
        let pw = DispatchQueue.main.sync { Archive.passwords[d.payload.archive] }
        do {
            let tmp = try Core.archivePeek(d.payload.archive, d.payload.inner, password: pw)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: tmp), to: url)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }
}

/// `--selftest`: a folder → zip through the bridge → looked into like a folder → extracted next to it.
func archiveSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("архіви")
    let src = dir.appendingPathComponent("Звіт Київ")
    try? fm.createDirectory(at: src, withIntermediateDirectories: true)
    fm.createFile(atPath: src.appendingPathComponent("нотатки.txt").path, contents: Data("привіт".utf8))
    fm.createFile(atPath: src.appendingPathComponent(".DS_Store").path, contents: Data("x".utf8))
    func wait(_ id: UInt64) -> String {
        var s = try? Core.status(id)
        let until = Date().addingTimeInterval(20)
        while s?.finished != true, Date() < until { usleep(20_000); s = try? Core.status(id) }
        return s?.state ?? "—"
    }
    var detail = ""
    var ok = false
    if let id = try? Core.archiveCompress([src.path], format: "zip", name: "") {
        let st = wait(id)
        let zip = dir.appendingPathComponent("Звіт Київ.zip")
        let inside = (try? Core.archiveDir(zip.appendingPathComponent("Звіт Київ").path, password: nil, hidden: true))?.entries.map(\.name) ?? []
        try? fm.moveItem(at: src, to: dir.appendingPathComponent("оригінал"))
        var st2 = "—"
        if let x = try? Core.archiveExtract(ArcExtract(archive: zip.path)) { st2 = wait(x) }
        let back = (try? String(contentsOf: src.appendingPathComponent("нотатки.txt"), encoding: .utf8)) ?? ""
        ok = st == "done" && inside == ["нотатки.txt"] && st2 == "done" && back == "привіт" && Core.archiveSplit(zip.appendingPathComponent("Звіт Київ").path)?.inner == "Звіт Київ"
        detail = "\(st), всередині \(inside.joined(separator: ",")), \(st2)"
    }
    check("архіви: zip → перегляд → розпакування через міст", ok, detail)

    // The pane itself: the zip opens like a folder, goes deeper, Quick Look gets a temporary copy, up leaves it.
    let zip = dir.appendingPathComponent("Звіт Київ.zip")
    let pane = Pane(start: dir)
    pane.go(zip)
    let top = pane.entries.map(\.name)
    pane.go(zip.appendingPathComponent("Звіт Київ"))
    let deeper = pane.entries.map(\.name)
    pane.select(paths: [zip.appendingPathComponent("Звіт Київ/нотатки.txt").path])
    let ql = pane.previewURLs().first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    let menu = Archive.actions(for: pane.selectedEntries().map(\.url), in: pane).map(\.id)
    pane.up(); pane.up()
    let back = pane.archive == nil && pane.tab.url.standardizedFileURL == dir.standardizedFileURL && pane.selectedEntries().first?.name == "Звіт Київ.zip"
    let outside = Archive.actions(for: [zip], in: pane).map(\.id)
    check("архіви: zip у панелі як тека, Quick Look, вгору", top == ["Звіт Київ"] && deeper == ["нотатки.txt"] && ql == "привіт" && back
          && menu == ["archive.extractHere", "archive.extractOther"] && outside == ["archive.extract", "archive.browse", "archive.zip", "archive.7z", "archive.encrypt"],
          "\(top) → \(deeper), QL «\(ql)», меню \(menu.joined(separator: ",")) / \(outside.joined(separator: ","))")
}

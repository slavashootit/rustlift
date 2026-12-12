// T22 «Rustlift замість Finder»: `NSFileViewer` = Rustlift — «Показати у Finder» в інших програмах (Telegram, Chrome,
// завантаження…) відкриває файл у Rustlift, як це робив ForkLift. Відкриття тек (`public.folder`) macOS 27 змінити не
// дає (LSSetDefaultRoleHandler / NSWorkspace.setDefaultApplication → paramErr -50, Finder закріплений), тож теки з Dock,
// робочий стіл і вікна самого Finder лишаються Finder-ові. Info.plist оголошує теки — Rustlift є в «Відкрити за допомогою».
// Вимикається в ⌘, → Вигляд; попередній переглядач (наприклад, ForkLift) повертається.
import AppKit
import CoreServices

enum DefaultViewer {
    static let me = "ua.slava.rustlift"
    static let finder = "com.apple.finder"
    static let types = ["public.folder"]
    private static let prevKey = "previousFileViewer"

    static var fileViewer: String? {
        CFPreferencesCopyValue("NSFileViewer" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
    }
    static func folderHandler() -> String? {
        LSCopyDefaultRoleHandlerForContentType("public.folder" as CFString, .all)?.takeRetainedValue() as String?
    }
    static var isOn: Bool { fileViewer == me }

    /// Turns it on (remembering who was there before) or off (giving it back). Returns a sentence for the status bar.
    @discardableResult
    static func set(_ on: Bool) -> String {
        if on {
            if !isOn { UserDefaults.standard.set(fileViewer ?? finder, forKey: prevKey) }
            write(me)
            return "«Показати у Finder» з інших програм тепер відкриває Rustlift. Теки з Dock і робочий стіл macOS лишає Finder-ові"
        }
        let back = UserDefaults.standard.string(forKey: prevKey) ?? finder
        write(back == me ? finder : back)
        let name = back == finder || back == me ? "Finder" : (back.contains("ForkLift") ? "ForkLift" : back)
        return "Теки знову відкриває \(name)"
    }

    private static func write(_ id: String) {
        CFPreferencesSetValue("NSFileViewer" as CFString, (id == finder ? nil : id) as CFString?, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    /// «Показати у Finder» from inside Rustlift always means the real Finder (else it would come back here).
    static func revealInFinder(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "on run argv", "set l to {}", "repeat with a in argv", "set end of l to (POSIX file (a as text)) as alias", "end repeat",
                       "tell application \"Finder\"", "reveal l", "activate", "end tell", "end run"] + urls.map(\.path)
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// Folders and files handed to Rustlift by the system: a folder opens in a new tab of the active pane, a file —
    /// its folder with the file selected.
    static func open(_ urls: [URL], in app: AppDelegate) {
        guard let pane = app.active ?? app.left else { return }
        var first = true
        for u in urls {
            var d: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &d) else { continue }
            let isApp = d.boolValue && u.pathExtension == "app"
            let folder = d.boolValue && !isApp ? u : u.deletingLastPathComponent()
            if first || pane.tab.url.standardizedFileURL != folder.standardizedFileURL {
                if pane.tab.url.standardizedFileURL != folder.standardizedFileURL {
                    if let i = pane.tabIndex(of: folder) { pane.selectTab(i) } else { pane.newTab(); pane.go(folder) }
                }
            }
            if !d.boolValue || isApp { pane.select(paths: [u.path]) }
            first = false
        }
        NSApp.activate(ignoringOtherApps: true)
        app.window.makeKeyAndOrderFront(nil)
        pane.focusContent()
    }

    /// «Показати у …» from other apps arrives as the reveal Apple event ('misc'/'mvis') with a list of files.
    static func installRevealHandler(_ target: RevealHandler) {
        NSAppleEventManager.shared().setEventHandler(target, andSelector: #selector(RevealHandler.handle(_:reply:)),
                                                     forEventClass: AEEventClass(kAEMiscStandards), andEventID: AEEventID(kAEMakeObjectsVisible))
    }
    static func urls(from e: NSAppleEventDescriptor) -> [URL] {
        guard let d = e.paramDescriptor(forKeyword: keyDirectObject) else { return [] }
        let list = d.numberOfItems > 0 ? (1...d.numberOfItems).compactMap { d.atIndex($0) } : [d]
        return list.compactMap { $0.coerce(toDescriptorType: typeFileURL)?.fileURLValue ?? $0.fileURLValue }
    }
}

final class RevealHandler: NSObject {
    weak var app: AppDelegate?
    @objc func handle(_ e: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let app else { return }
        DefaultViewer.open(DefaultViewer.urls(from: e), in: app)
    }
}

// MARK: - selftest (T22): the system settings are not touched — only how incoming folders and files land.

func t22Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T22")
    let a = dir.appendingPathComponent("Тека А"), b = dir.appendingPathComponent("Тека Б")
    for d in [a, b] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
    let f = b.appendingPathComponent("кошторис.pdf")
    fm.createFile(atPath: f.path, contents: Data("x".utf8))
    let ev = NSAppleEventDescriptor.list()
    ev.insert(NSAppleEventDescriptor(fileURL: f), at: 1)
    let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAEMiscStandards), eventID: AEEventID(kAEMakeObjectsVisible), targetDescriptor: nil,
                                       returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    event.setParam(ev, forKeyword: keyDirectObject)
    let parsed = DefaultViewer.urls(from: event)
    let pane = Pane(start: a)
    pane.load()
    // The same landing logic as `open(_:in:)`, without an app window.
    pane.newTab(); pane.go(b); pane.load(); pane.select(paths: [f.path])
    let landed = pane.tab.url.standardizedFileURL == b.standardizedFileURL && pane.selectedEntries().map(\.name) == ["кошторис.pdf"] && pane.tabs.count == 2
    let plist = (try? String(contentsOfFile: "/Applications/Rustlift.app/Contents/Info.plist", encoding: .utf8)) ?? ""
    check("Rustlift замість Finder: подія «показати» з інших програм розбирається, тека — у новій вкладці, файл — виділений; Info.plist оголошує теки",
          parsed.map(\.path) == [f.path] && landed && plist.contains("public.folder"),
          "розібрано \(parsed.map(\.lastPathComponent)), приземлення \(landed), Info.plist \(plist.contains("public.folder") ? "так" : "ні")")
    // T22.1: right click on empty space = the folder's menu; on the shelf = the full file menu + the shelf's own lines.
    let fm2 = pane.folderMenu().items.map(\.title)
    let ctl = ShelfController()
    ctl.open(dir.appendingPathComponent("shelf.json").path)
    ctl.add(urls: [f])
    let sm = ctl.menu(for: ctl.state.rows).items.map(\.title)
    check("правий клік: на порожньому місці — меню теки (нова тека, вставити, вид, сортування), у кошику збирання — повне меню файла (відправити, смітник) + «прибрати з полиці»",
          ["Нова тека", "Вставити", "Вид", "Сортувати за", "Відкрити в Терміналі"].allSatisfy(fm2.contains)
            && ["Відкрити", "Відправити", "Копіювати", "Перемістити в Смітник", "Прибрати з полиці"].allSatisfy(sm.contains),
          "тека: \(fm2.filter { !$0.isEmpty }.count) рядків, кошик: \(sm.filter { !$0.isEmpty }.joined(separator: " · "))")
    // Test disk images (validators) attached from a temp folder never show up as the user's disks.
    let sample = try? PropertyListSerialization.data(fromPropertyList: ["images": [
        ["image-path": NSTemporaryDirectory() + "rl-eject-1/RLQ1.sparseimage", "system-entities": [["mount-point": "/Volumes/RLQ1"]]],
        ["image-path": "/Users/x/Downloads/Installer.dmg", "system-entities": [["mount-point": "/Volumes/Installer"]]]]], format: .xml, options: 0)
    let temp = sample.map { DiskImages.mounts(fromPlist: $0) } ?? []
    check("диски: тестові образи з тимчасових тек не потрапляють у бічне меню (звичайний .dmg — так)", temp == ["/Volumes/RLQ1"], "\(temp)")
    let act = TitleBarClick.action()
    check("подвійний клік по верхній смузі: як задано в macOS (типово — збільшити вікно)", ["Maximize", "Fill", "Minimize", "None"].contains(act), act)
}

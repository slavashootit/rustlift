// T24: what Rustlift opens with. The tabs of both panes as they were at the last quit (saved after every change, so
// a forced quit keeps them too); the first start after a Mac restart opens Downloads on both sides.
import AppKit

enum SessionState {
    struct Side { var tabs: [URL]; var index: Int }
    static var defaults = UserDefaults.standard
    /// Tests replace the boot time.
    static var bootTime: () -> Int = SessionState.systemBootTime

    /// When macOS last started (seconds since 1970), from `kern.boottime`.
    static func systemBootTime() -> Int {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Int(tv.tv_sec)
    }

    static var downloads: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads") }

    static func save(left: ([URL], Int), right: ([URL], Int)) {
        defaults.set(left.0.map(\.path), forKey: "session.left")
        defaults.set(left.1, forKey: "session.leftIndex")
        defaults.set(right.0.map(\.path), forKey: "session.right")
        defaults.set(right.1, forKey: "session.rightIndex")
        defaults.set(bootTime(), forKey: "session.boot")
    }

    /// A torn-off window as it was at the last save: its tabs, the active one and where it stood.
    struct Torn { var tabs: [URL]; var index: Int; var frame: NSRect }

    static func saveTorn(_ wins: [(tabs: [URL], index: Int, frame: NSRect)]) {
        defaults.set(wins.map { ["tabs": $0.tabs.map(\.path), "index": $0.index, "frame": NSStringFromRect($0.frame)] as [String: Any] }, forKey: "session.torn")
    }

    /// Windows that were open at the last quit. After a Mac restart (like the panes) none come back; gone folders and
    /// windows left on a screen that is no longer there are dropped or moved onto the main screen.
    static func restoreTorn() -> [Torn] {
        guard abs(defaults.integer(forKey: "session.boot") - bootTime()) <= 2,
              let raw = defaults.array(forKey: "session.torn") as? [[String: Any]] else { return [] }
        let fm = FileManager.default
        return raw.compactMap { d in
            let urls = ((d["tabs"] as? [String]) ?? []).map { URL(fileURLWithPath: $0) }.filter {
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue
            }
            guard !urls.isEmpty else { return nil }
            var frame = NSRectFromString((d["frame"] as? String) ?? "")
            if frame.width < 420 || frame.height < 300 { frame = NSRect(x: 120, y: 120, width: 900, height: 560) }
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }), let main = NSScreen.main?.visibleFrame {
                frame.origin = NSPoint(x: main.minX + 60, y: main.maxY - frame.height - 60)
            }
            return Torn(tabs: urls, index: min(max((d["index"] as? Int) ?? 0, 0), urls.count - 1), frame: frame)
        }
    }

    static func restore() -> (left: Side, right: Side, fresh: Bool) {
        let fresh = Side(tabs: [downloads], index: 0)
        // Before T24 only one folder per pane was kept ("left"/"right"): take them once instead of a cold start.
        if defaults.object(forKey: "session.boot") == nil, let l = defaults.string(forKey: "left"), let r = defaults.string(forKey: "right") {
            defaults.set([l], forKey: "session.left"); defaults.set([r], forKey: "session.right")
            defaults.set(bootTime(), forKey: "session.boot")
        }
        // A different boot time = the Mac was restarted since the last save (or nothing was saved yet).
        guard abs(defaults.integer(forKey: "session.boot") - bootTime()) <= 2 else { return (fresh, fresh, true) }
        func side(_ key: String) -> Side {
            let fm = FileManager.default
            let urls = (defaults.stringArray(forKey: "session." + key) ?? []).map { URL(fileURLWithPath: $0) }.filter {
                var d: ObjCBool = false
                return fm.fileExists(atPath: $0.path, isDirectory: &d) && d.boolValue
            }
            guard !urls.isEmpty else { return fresh }
            // One folder — one tab; the folder that was in front stays in front.
            let front = urls[min(max(defaults.integer(forKey: "session." + key + "Index"), 0), urls.count - 1)].standardizedFileURL.path
            var seen = Set<String>()
            let once = urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
            return Side(tabs: once, index: once.firstIndex { $0.standardizedFileURL.path == front } ?? 0)
        }
        return (side("left"), side("right"), false)
    }
}

// MARK: - selftest

func t24Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let a = base.appendingPathComponent("T24/Ліва"), b = base.appendingPathComponent("T24/Права"), c = base.appendingPathComponent("T24/Ще")
    for d in [a, b, c] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
    let suite = "rustlift-selftest-session-\(getpid())"
    let old = (SessionState.defaults, SessionState.bootTime)
    SessionState.defaults = UserDefaults(suiteName: suite)!
    defer { UserDefaults().removePersistentDomain(forName: suite); SessionState.defaults = old.0; SessionState.bootTime = old.1 }
    SessionState.bootTime = { 1000 }
    let first = SessionState.restore()
    SessionState.save(left: ([a, c], 1), right: ([b], 0))
    let again = SessionState.restore()
    try? fm.removeItem(at: c)                    // a tab whose folder is gone is skipped
    let gone = SessionState.restore()
    SessionState.bootTime = { 5000 }             // the Mac was restarted
    let reboot = SessionState.restore()
    let dl = SessionState.downloads.path
    func paths(_ s: SessionState.Side) -> [String] { s.tabs.map { $0.standardizedFileURL.path } }
    let (pa, pb, pc) = (a.standardizedFileURL.path, b.standardizedFileURL.path, c.standardizedFileURL.path)
    check("запуск: вкладки обох панелей як були при закритті (зниклі теки пропускаються); після перезавантаження Мака — Downloads з обох боків",
          first.fresh && paths(first.left) == [dl] && paths(again.left) == [pa, pc] && again.left.index == 1 && paths(again.right) == [pb]
            && paths(gone.left) == [pa] && gone.left.index == 0 && reboot.fresh && paths(reboot.left) == [dl] && paths(reboot.right) == [dl],
          "перший запуск \(first.left.tabs.map(\.lastPathComponent)), знову \(again.left.tabs.map(\.lastPathComponent))/\(again.left.index), після ребута \(reboot.right.tabs.map(\.lastPathComponent))")
}

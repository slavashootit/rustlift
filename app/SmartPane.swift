// A smart folder shown inside a pane like an ordinary folder: a virtual path whose rows are real files.
import AppKit

enum SmartPane {
    static let root = "/.rustlift-smart"
    static let limit: UInt32 = 500
    /// the user (2026-12-07): «Останні рендери» are the last 50 files; other smart folders show up to `limit`.
    static func cap(_ s: SmartFolder) -> Int { s.plan == nil && s.query == "рендери" ? 50 : Int(limit) }
    static let readOnly = "Це розумна тека: вона лише збирає файли з різних місць. Поклади файл у звичайну теку."
    /// Filled by the library, so a tab can find its smart folder by id.
    static var folders: () -> [SmartFolder] = { [] }

    static func url(_ s: SmartFolder) -> URL { URL(fileURLWithPath: root + "/" + s.id, isDirectory: true) }
    static func isSmart(_ u: URL) -> Bool { u.path.hasPrefix(root + "/") }
    static func folder(_ u: URL) -> SmartFolder? { isSmart(u) ? folders().first { $0.id == u.lastPathComponent } : nil }
    static func title(_ u: URL) -> String? { isSmart(u) ? folder(u)?.name ?? "Розумна тека" : nil }

    /// The newest matches that are on a plugged-in disk right now.
    static func entries(_ s: SmartFolder) throws -> [Entry] {
        let answer: Answer
        if let p = s.plan { answer = try Core.runPlan(p, limit: limit) }
        else if let a = Core.assist(s.query, limit: limit) { answer = a }
        else { return [] }
        let fm = FileManager.default
        // Newest first from the core; the cap is applied after dropping files whose disk is away.
        let here: [Entry] = answer.results.hits.compactMap { h in
            guard fm.fileExists(atPath: h.path) else { return nil }
            return Entry(name: h.name, path: h.path, is_dir: h.is_dir, is_link: false, hidden: false, size: h.size, mtime: h.mtime,
                         ext: (h.name as NSString).pathExtension.lowercased())
        }
        return Array(here.prefix(cap(s)))
    }
}

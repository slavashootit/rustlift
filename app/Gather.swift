// T30: «Нова тека з виділеним» (⌃⌘N) — a new folder next to the selection, the selection moves into it,
// one ⌘Z puts everything back.
import AppKit

enum Gather {
    /// Running move jobs that fill a new folder: job id → that folder.
    static var jobs: [UInt64: String] = [:]

    /// Creates the folder (a taken name gets « 2») and starts moving the items into it.
    static func start(_ urls: [URL], in parent: URL, name: String) throws -> (job: UInt64, dir: URL) {
        let dir = URL(fileURLWithPath: try Core.mkdir(parent.path, name), isDirectory: true)
        do {
            let id = try Core.startJob(.move, urls.map(\.path), to: dir.path)
            jobs[id] = dir.path
            return (id, dir)
        } catch {
            removeIfEmpty(dir.path)
            throw error
        }
    }

    /// ⌘Z: the items go back, then the folder goes too — unless something else has appeared in it meanwhile.
    static func undo(_ dir: String, _ pairs: [(String, String)]) throws {
        for (from, to) in pairs { try FileManager.default.moveItem(atPath: to, toPath: from) }
        removeIfEmpty(dir)
    }

    static func removeIfEmpty(_ dir: String) {
        let fm = FileManager.default
        guard let kids = try? fm.contentsOfDirectory(atPath: dir), kids.allSatisfy({ $0 == ".DS_Store" || $0.hasPrefix("._") }) else { return }
        try? fm.removeItem(atPath: dir)
    }

    static func title(_ count: Int) -> String { count > 1 ? "Нова тека з виділеним (\(count))" : "Нова тека з виділеним" }
}

func gatherSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let moveKey = Actions.all(nil).first { $0.id == "edit.pasteMove" }
    check("⌥⌘V «Перемістити сюди» є в меню «Редагування»", moveKey?.menu == "Редагування" && moveKey?.key == "v" && moveKey?.mods == [.command, .option], moveKey?.keyLabel ?? "нема")
    let dir = base.appendingPathComponent("Скласти")
    try? fm.createDirectory(at: dir.appendingPathComponent("Тека"), withIntermediateDirectories: true)
    for n in ["а.txt", "б.txt", "лишається.txt"] { fm.createFile(atPath: dir.appendingPathComponent(n).path, contents: Data(n.utf8)) }
    let picked = ["а.txt", "б.txt", "Тека"].map { dir.appendingPathComponent($0) }

    let pane = Pane(start: dir)
    pane.load()
    pane.select(paths: Set(pane.entries.filter { $0.name != "лишається.txt" }.map(\.path)))
    let item = pane.contextMenu().items.first { $0.title == Gather.title(3) }
    check("T30: у правому кліку є «Нова тека з виділеним (3)» з ⌃⌘N", item?.keyEquivalent == "n" && item?.keyEquivalentModifierMask == [.command, .control],
          pane.contextMenu().items.map(\.title).joined(separator: " · "))

    do {
        let (id, made) = try Gather.start(picked, in: dir, name: "Тека")
        var s = try Core.status(id)
        let deadline = Date().addingTimeInterval(10)
        while !s.finished && Date() < deadline { usleep(20_000); s = try Core.status(id) }
        Gather.jobs[id] = nil
        let inside = (try fm.contentsOfDirectory(atPath: made.path)).sorted()
        check("T30: виділене переїхало в нову теку, зайнята назва дістала «2», решта на місці",
              s.state == "done" && made.lastPathComponent == "Тека 2" && inside.count == 3 && fm.fileExists(atPath: dir.appendingPathComponent("лишається.txt").path),
              "\(made.lastPathComponent): \(inside.joined(separator: ", "))")
        try Gather.undo(made.path, s.pairs.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil })
        check("T30: один ⌘Z повертає все й прибирає порожню теку", picked.allSatisfy { fm.fileExists(atPath: $0.path) } && !fm.fileExists(atPath: made.path), "")
    } catch { check("T30: виділене переїхало в нову теку", false, error.localizedDescription) }
}

/// Copied text → a plain text document (⌘V in a folder).
enum PasteText {
    static func clipboard() -> String? {
        let t = NSPasteboard.general.string(forType: .string)
        return t?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? t : nil
    }

    /// «Текст.txt», «Текст (2).txt»…; never writes over a file.
    static func write(_ text: String, into dir: URL) throws -> URL {
        var n = 1
        while true {
            let file = dir.appendingPathComponent(n == 1 ? "Текст.txt" : "Текст (\(n)).txt")
            do {
                try Data(text.utf8).write(to: file, options: .withoutOverwriting)
                return file
            } catch CocoaError.fileWriteFileExists { n += 1 }
        }
    }
}

func pasteTextSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let dir = base.appendingPathComponent("вставка-тексту")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let one = try? PasteText.write("перший\nрядок", into: dir)
    let two = try? PasteText.write("другий", into: dir)
    let read = { (u: URL?) in u.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "—" }
    check("⌘V тексту: новий .txt, старий не перезаписано",
          one?.lastPathComponent == "Текст.txt" && two?.lastPathComponent == "Текст (2).txt" && read(one) == "перший\nрядок" && read(two) == "другий",
          "\(one?.lastPathComponent ?? "—"), \(two?.lastPathComponent ?? "—")")
}

// Swift side of the Rust core: thin wrappers that decode the JSON replies.
import Foundation

struct Entry: Decodable, Hashable {
    let name: String
    let path: String
    let is_dir: Bool
    let is_link: Bool
    let hidden: Bool
    let size: UInt64
    let mtime: Int64
    let ext: String
    /// The kind is said outright: without it URL asks the disk (lstat), and a silent server would hold the main thread.
    var url: URL { URL(fileURLWithPath: path, isDirectory: is_dir && !is_link) }
}

extension URL {
    /// `standardizedFileURL`, except on a server: there the path stays as it is, because the system version asks the disk
    /// whether the path exists, and a silent server would hold the main thread.
    var std: URL { isFileURL && Servers.isRemote(path) ? self : standardizedFileURL }
}

struct Listing: Decodable { let path: String; let entries: [Entry] }

/// One file of a running copy / move.
struct JobFile: Decodable, Equatable {
    let name: String
    let size: UInt64
    let done: UInt64
    let finished: Bool
}

struct JobStatus: Decodable {
    let paused: Bool
    let waiting: Bool
    let pos: Int
    let state: String
    let total_bytes: UInt64
    let done_bytes: UInt64
    let total_files: UInt64
    let done_files: UInt64
    let error: String?
    let pairs: [[String]]
    var current: [ItemProgress]? = nil
    var finished: Bool { state == "done" || state == "failed" || state == "cancelled" }
}

struct Volume: Codable {
    var uuid: String
    var name: String
    var path: String
    var total: UInt64
    var free: UInt64
    var fs: String
    var removable: Bool
    var online: Bool
    var last_seen: Int64
    /// Mounted from a disk image (.dmg): listed while mounted, never remembered «у шухляді», never indexed.
    var image: Bool = false
}

enum CoreError: Error, LocalizedError {
    case failed(String)
    var errorDescription: String? { if case .failed(let s) = self { return s }; return nil }
}

private struct Reply<T: Decodable>: Decodable { let ok: Bool; let data: T?; let error: String? }

enum Core {
    private static func call<T: Decodable>(_ raw: UnsafeMutablePointer<CChar>?, _ type: T.Type) throws -> T {
        guard let raw else { throw CoreError.failed("ядро не відповіло") }
        defer { rl_free(raw) }
        let r = try JSONDecoder().decode(Reply<T>.self, from: Data(bytes: raw, count: strlen(raw)))
        guard r.ok, let d = r.data else { throw CoreError.failed(r.error ?? "невідома помилка") }
        return d
    }

    static func callPublic<T: Decodable>(_ raw: UnsafeMutablePointer<CChar>?, _ type: T.Type) throws -> T { try call(raw, type) }

    static func version() -> String { (try? call(rl_version(), String.self)) ?? "?" }

    static func list(_ dir: String, hidden: Bool) throws -> Listing {
        try call(rl_list_dir(dir, hidden), Listing.self)
    }

    enum Kind: UInt8 { case copy = 0, move = 1, convert = 2, archive = 3 }  // convert (T14), archive (T16): never passed to rl_job_start

    static func startJob(_ kind: Kind, _ srcs: [String], to dest: String) throws -> UInt64 {
        let json = String(data: try JSONEncoder().encode(srcs), encoding: .utf8)!
        return try call(rl_job_start(kind.rawValue, json, dest), UInt64.self)
    }

    static func status(_ id: UInt64) throws -> JobStatus { try call(rl_job_status(id), JobStatus.self) }
    static func files(_ id: UInt64) -> [JobFile] { (try? call(rl_job_files(id), [JobFile].self)) ?? [] }
    static func cancel(_ id: UInt64) { rl_job_cancel(id) }
    static func pause(_ id: UInt64, _ on: Bool) { rl_job_pause(id, on ? 1 : 0) }
    static func move(_ id: UInt64, up: Bool) { rl_job_move(id, up ? 1 : 0) }

    static func mkdir(_ dir: String, _ name: String) throws -> String { try call(rl_mkdir(dir, name), String.self) }
    static func rename(_ path: String, _ name: String) throws -> String { try call(rl_rename(path, name), String.self) }

    /// Selftest and snapshots point this at a throwaway file, so the real disk registry is never written by them.
    static var volumesRegistry = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Rustlift/volumes.json").path

    static func mergeVolumes(_ mounted: [Volume]) -> [Volume] {
        let reg = volumesRegistry
        let json = String(data: (try? JSONEncoder().encode(mounted)) ?? Data("[]".utf8), encoding: .utf8)!
        return (try? call(rl_volumes_merge(reg, json), [Volume].self)) ?? mounted
    }

    /// Forgets an unplugged disk: off the «Диски» list and its catalog out of search.
    @discardableResult static func forgetVolume(key: String) -> Bool {
        (try? call(rl_volume_forget(volumesRegistry, key), Bool.self)) ?? false
    }
}

struct MediaInfo: Decodable {
    let path: String
    let kind: String
    let duration: Double
    let width: UInt32
    let height: UInt32
    let fps: Double
    let vfr: Bool
    let codec: String
    let bitrate: UInt64
    let audio: String
    let bit_depth: UInt8
    let hdr: String
    let error: String?
}

extension Core {
    static let mediaCache = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Rustlift/media-cache.json").path

    /// Blocking: call off the main thread.
    static func probe(_ paths: [String]) throws -> [MediaInfo] {
        let json = String(data: try JSONEncoder().encode(paths), encoding: .utf8)!
        return try callPublic(rl_media_probe(mediaCache, json), [MediaInfo].self)
    }
}

enum Media {
    static let video: Set<String> = ["mov", "mp4", "m4v", "mxf", "mkv", "avi", "mts", "m2ts", "webm", "mpg", "mpeg", "3gp", "braw", "r3d", "insv", "lrv", "hevc"]
    static let audio: Set<String> = ["wav", "mp3", "aac", "m4a", "flac", "aif", "aiff", "ogg", "opus"]
    static let image: Set<String> = ["jpg", "jpeg", "png", "heic", "tif", "tiff", "dng", "webp", "exr", "psd"]
    static func probeable(_ e: Entry) -> Bool { !e.is_dir && (video.contains(e.ext) || audio.contains(e.ext) || image.contains(e.ext)) }
    static func isAV(_ e: Entry) -> Bool { !e.is_dir && (video.contains(e.ext) || audio.contains(e.ext)) }

    static func duration(_ s: Double) -> String {
        guard s > 0 else { return "" }
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
    static func fps(_ m: MediaInfo) -> String {
        if m.vfr { return "змінний" }
        guard m.fps > 0 else { return "" }
        if abs(m.fps - m.fps.rounded()) < 0.01 { return String(Int(m.fps.rounded())) }
        return String(format: "%.2f", m.fps).replacingOccurrences(of: ".", with: ",")
    }
    static func frame(_ m: MediaInfo) -> String { m.width > 0 ? "\(m.width)×\(m.height)" : "" }
    static func codec(_ m: MediaInfo) -> String { m.hdr.isEmpty ? m.codec : "\(m.codec) \(m.hdr)" }
    static func details(_ m: MediaInfo) -> String {
        if let e = m.error { return e }
        var parts: [String] = []
        if m.bitrate > 0 { parts.append(String(format: "%.1f Мбіт/с", Double(m.bitrate) / 1_000_000).replacingOccurrences(of: ".", with: ",")) }
        if m.vfr, m.fps > 0 { parts.append(String(format: "у середньому %.2f к/с", m.fps).replacingOccurrences(of: ".", with: ",")) }
        if m.bit_depth > 0 { parts.append("\(m.bit_depth) біт") }
        if !m.hdr.isEmpty { parts.append("HDR \(m.hdr)") }
        parts.append(m.audio.isEmpty ? (m.kind == "video" ? "без звуку" : "") : "звук: \(m.audio)")
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

struct IndexStatus: Decodable {
    let uuid: String
    let name: String
    let files: UInt64
    let scanned_at: Int64
    let scanning: Bool
    let seen: UInt64
}

struct SearchHit: Decodable {
    let name: String
    let path: String
    let is_dir: Bool
    let size: UInt64
    let mtime: Int64
    let uuid: String
    let volume: String
}

struct SearchResults: Decodable {
    let hits: [SearchHit]
    let total: Int
    let millis: Double
}

extension Core {
    static let indexDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Rustlift/index").path

    @discardableResult
    /// Paths that just changed: the search finds them (or stops finding them) before any rescan.
    static func indexLive(_ paths: [String]) {
        guard let d = try? JSONEncoder().encode(paths), let json = String(data: d, encoding: .utf8) else { return }
        _ = try? callPublic(rl_index_live(json), Int.self)
    }

    static func indexInit() -> [IndexStatus] { (try? callPublic(rl_index_init(indexDir), [IndexStatus].self)) ?? [] }
    static func indexStatus() -> [IndexStatus] { (try? callPublic(rl_index_status(), [IndexStatus].self)) ?? [] }
    @discardableResult
    static func indexScan(uuid: String, name: String, roots: [String]) -> Bool {
        let json = String(data: (try? JSONEncoder().encode(roots)) ?? Data("[]".utf8), encoding: .utf8)!
        return (try? callPublic(rl_index_scan(uuid, name, json), Bool.self)) ?? false
    }
    static func search(_ q: String, limit: UInt32 = 300) -> SearchResults {
        (try? callPublic(rl_index_search(q, limit), SearchResults.self)) ?? SearchResults(hits: [], total: 0, millis: 0)
    }
}

/// "5 хв тому", "2 год тому", "30.11".
func ago(_ t: Int64) -> String {
    let s = Int(Date().timeIntervalSince1970) - Int(t)
    if s < 90 { return "щойно" }
    if s < 3600 { return "\(s / 60) хв тому" }
    if s < 86400 { return "\(s / 3600) год тому" }
    return T.dayFmt.string(from: Date(timeIntervalSince1970: TimeInterval(t)))
}

func count(_ n: UInt64) -> String {
    n >= 1_000_000 ? String(format: "%.1f млн", Double(n) / 1e6).replacingOccurrences(of: ".", with: ",")
        : n >= 1000 ? "\(n / 1000) тис." : "\(n)"
}

struct Plan: Codable {
    var words: [String] = []
    var kind = ""
    /// The word that set `kind` (T28): it is also searched as a name after the files of that kind.
    var kind_word = ""
    var date_from = ""
    var date_to = ""
    var min_size_mb: Double = 0
    var disk = ""
    var action = ""
    var folder_name = ""
    var chips: [[String]] = []
    /// Projects to search in (T8): names; several = any of them.
    var projects: [String] = []
    // T23: more ways to narrow (conversation, Claude's tools).
    var max_size_mb: Double = 0
    var exclude: [String] = []
    var sort = ""
    var under: [String] = []
    var min_duration_s: Double = 0
    var max_duration_s: Double = 0
    var min_height: Int = 0
    var isSimple: Bool { kind.isEmpty && date_from.isEmpty && date_to.isEmpty && min_size_mb == 0 && disk.isEmpty && projects.isEmpty && (action.isEmpty || action == "show")
        && max_size_mb == 0 && exclude.isEmpty && sort.isEmpty && under.isEmpty && min_duration_s == 0 && max_duration_s == 0 && min_height == 0 }
}

extension Plan {
    /// Claude answers with only the fields it was asked for: anything missing takes the default.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        self.init()
        words = (try? c.decodeIfPresent([String].self, forKey: .words)) ?? []
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? ""
        kind_word = (try? c.decodeIfPresent(String.self, forKey: .kind_word)) ?? ""
        date_from = (try? c.decodeIfPresent(String.self, forKey: .date_from)) ?? ""
        date_to = (try? c.decodeIfPresent(String.self, forKey: .date_to)) ?? ""
        min_size_mb = (try? c.decodeIfPresent(Double.self, forKey: .min_size_mb)) ?? 0
        disk = (try? c.decodeIfPresent(String.self, forKey: .disk)) ?? ""
        action = (try? c.decodeIfPresent(String.self, forKey: .action)) ?? ""
        folder_name = (try? c.decodeIfPresent(String.self, forKey: .folder_name)) ?? ""
        chips = (try? c.decodeIfPresent([[String]].self, forKey: .chips)) ?? []
        projects = (try? c.decodeIfPresent([String].self, forKey: .projects)) ?? []
        max_size_mb = (try? c.decodeIfPresent(Double.self, forKey: .max_size_mb)) ?? 0
        exclude = (try? c.decodeIfPresent([String].self, forKey: .exclude)) ?? []
        sort = (try? c.decodeIfPresent(String.self, forKey: .sort)) ?? ""
        under = (try? c.decodeIfPresent([String].self, forKey: .under)) ?? []
        min_duration_s = (try? c.decodeIfPresent(Double.self, forKey: .min_duration_s)) ?? 0
        max_duration_s = (try? c.decodeIfPresent(Double.self, forKey: .max_duration_s)) ?? 0
        min_height = (try? c.decodeIfPresent(Int.self, forKey: .min_height)) ?? 0
    }
}

struct Answer: Decodable {
    let plan: Plan
    let results: SearchResults
}

/// One line of the `#…` drop-down: a project and where it lies.
struct ProjectHint: Decodable {
    let name: String
    let folders: [String]
    let score: UInt32
}

extension Core {
    /// Projects a typed `#…` could mean, best first.
    static func projectsSuggest(_ typed: String, limit: UInt32 = 8) -> [ProjectHint] {
        (try? callPublic(rl_projects_suggest(typed, limit), [ProjectHint].self)) ?? []
    }
    /// Tells the core where the project filter reads projects from (the registry and the project texts).
    static func projectsSource(file: String, root: String) {
        _ = try? callPublic(rl_projects_source(file, root), Bool.self)
    }
    static func assist(_ text: String, limit: UInt32 = 300) -> Answer? { try? callPublic(rl_assist(text, limit), Answer.self) }
    static func runPlan(_ plan: Plan, limit: UInt32 = 300) throws -> Answer {
        let json = String(data: try JSONEncoder().encode(plan), encoding: .utf8)!
        return try callPublic(rl_assist_plan(json, limit), Answer.self)
    }
}

/// The slow, smart layer: asks Claude (the user's subscription, via the `claude` CLI) to turn a request into a plan.
enum Brain {
    static var cli: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func prompt(_ text: String, disks: [String], projects: [String] = Core.projectsSuggest("#", limit: 200).map(\.name)) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return """
        Ти — мозок файлового менеджера Rustlift. Перетвори запит користувача на план пошуку. Відповідай ЛИШЕ одним JSON-об'єктом, без пояснень і без ```.
        Сьогодні \(f.string(from: Date())). Диски: \(disks.joined(separator: ", ")).
        Проєкти: \(projects.isEmpty ? "—" : projects.joined(separator: "; ")).
        Поля:
        "words": збережи всі змістовні слова (клієнти, люди, місця, проєкти, теми; "китайців"→"кита" і додай англійський відповідник "china"/"cn", якщо доречно). Масив слів для пошуку в назвах файлів і тек на шляху (основа слова без закінчення: "дрони"→"дрон"; числа як є; розширення з крапкою ".mp4"); без службових слів.
        "kind": "video" | "photo" | "audio" | "docs" (документи) | "pdf" | "table" (таблиці) | "slides" (презентації) | "design" (макети PSD/AI/Figma) | "renders" (рендери: фото й відео з тек !RENDER/_RENDERS/renders, і чернетки, і фінали) | "archive" (архіви zip/rar/7z/dmg; але «тека архів» = kind "folder" і слово "архів") | "davinci" | "blender" | "folder" | "" (будь-які файли).
        "date_from", "date_to": "РРРР-ММ-ДД" або "" (дата зміни файлу). Місяць без року — цього року, якщо він уже настав, інакше торішній (сьогоднішній рік бери з дати вище); назву місяця тоді не клади в "words".
        "min_size_mb": число або 0.
        "disk": одна з назв дисків, лише якщо користувач прямо назвав диск, інакше "" (не вгадуй).
        "action": "show" (знайти/показати) | "collect_copy" (зібрати копією в нову теку) | "collect_move" (перенести в нову теку) | "open".
        "folder_name": назва нової теки для collect_* (коротко, через _), інакше "".
        Проєкти (поле "projects"): масив назв зі списку «Проєкти» вище, лише якщо запит про проєкт («фінали альфатеха» → ["Альфатех"], «#кмду» → ["КМДУ"]); назву проєкту тоді НЕ клади в "words". Інакше [].
        Приклади: «рахунки фоп за листопад склади в одну теку» → {"words":["рахунк","фоп"],"kind":"","date_from":"2026-11-01","date_to":"2026-11-30","min_size_mb":0,"disk":"","action":"collect_copy","folder_name":"Рахунки_ФОП_листопад"}
        «презентації для клієнта на кінгстоні» → {"words":["клієнт"],"kind":"slides","date_from":"","date_to":"","min_size_mb":0,"disk":"KINGSTON","action":"show","folder_name":"","projects":[]}
        Запит: \(text)
        """
    }

    /// Runs off the main thread; `done` is called on the main thread.
    static func plan(_ text: String, disks: [String], done: @escaping (Result<Plan, Error>) -> Void) {
        guard let cli else { done(.failure(CoreError.failed("Не знайшов claude CLI"))); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = ["-p", "--model", "haiku", "--output-format", "text"]
            let input = Pipe(), output = Pipe()
            p.standardInput = input
            p.standardOutput = output
            p.standardError = Pipe()
            do { try p.run() } catch { DispatchQueue.main.async { done(.failure(error)) }; return }
            // The prompt goes through stdin: Process would turn Cyrillic arguments into NFD.
            input.fileHandleForWriting.write(prompt(text, disks: disks).data(using: .utf8)!)
            try? input.fileHandleForWriting.close()
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: killer)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            let s = String(data: data, encoding: .utf8) ?? ""
            let result: Result<Plan, Error>
            if let a = s.firstIndex(of: "{"), let b = s.lastIndex(of: "}"),
               var plan = try? JSONDecoder().decode(Plan.self, from: Data(s[a...b].utf8)) {
                // Dates from the offline layer are exact; Claude (haiku) sometimes puts last year on «листопад».
                if let local = Core.assist(text, limit: 1)?.plan, !local.date_from.isEmpty || !local.date_to.isEmpty {
                    plan.date_from = local.date_from
                    plan.date_to = local.date_to
                }
                result = .success(plan)
            } else {
                let auth = s.lowercased().contains("authenticate") || s.lowercased().contains("login")
                result = .failure(CoreError.failed(
                    auth ? "термінальний Claude розлогінився. Відкрий Термінал, запусти claude і набери /login"
                    : s.isEmpty ? "не відповів" : "відповів не планом: \(s.prefix(160))"))
            }
            DispatchQueue.main.async { done(result) }
        }
    }
}

// Conversion (T14, T25): «Перетворити ▸» in the file context menu, named by the task («Полегшити ▸ До 1080p / До 720p»,
// «Стиснути, щоб влізло…», «Витягти звук ▸», «У текст», «Зібрати в один PDF…», «Стиснути PDF ▸», «Сторінки…»), small
// sheets that remember the last choice, progress in the file's row. The work is a core job (convert.rs): status bar,
// cancel and ⌘Z as usual.
import AppKit
import AVFoundation

struct ConvTarget: Decodable { let id: String; let group: String; let title: String; let count: Int }

struct ConvOpts: Codable {
    var target = ""
    var quality: UInt8 = 90
    var max_side: UInt32 = 0
    var proxy = "prores"
    var mb: UInt32 = 25
    var dpi: UInt32 = 150
    var parallel = 0
    // T25
    var height: UInt32 = 1080
    var from: Double = 0
    var to: Double = 0
    var pdf_level = "mail"
    var page = "photo"
    var pages = ""
    var pages_mode = "keep"
    var name = ""
    // T31
    var speed: Double = 1.25
    var shift_pitch = false
    // T32
    var strength: UInt8 = 100

    init(target: String = "") { self.target = target }

    /// Choices saved by an older version lack the newer fields: take what is there, defaults for the rest.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        target = v(.target, ""); quality = v(.quality, 90); max_side = v(.max_side, 0); proxy = v(.proxy, "prores")
        mb = v(.mb, 25); dpi = v(.dpi, 150); parallel = v(.parallel, 0); height = v(.height, 1080)
        pdf_level = v(.pdf_level, "mail"); page = v(.page, "photo"); pages_mode = v(.pages_mode, "keep")
        speed = v(.speed, 1.25); shift_pitch = v(.shift_pitch, false)
        strength = v(.strength, 100)
        // trim, pages and the PDF name belong to one job: never carried over
    }
}

struct ItemProgress: Decodable { let path: String; let frac: Double }

extension Core {
    private static func json<T: Encodable>(_ v: T) -> String { String(data: (try? JSONEncoder().encode(v)) ?? Data("[]".utf8), encoding: .utf8)! }

    /// Conversions that fit at least one of the files (menu entries).
    static func convertTargets(_ paths: [String]) -> [ConvTarget] {
        (try? callPublic(rl_convert_targets(json(paths)), [ConvTarget].self)) ?? []
    }

    /// Starts a conversion job; returns its id (status and cancel like copy jobs).
    static func convert(_ paths: [String], _ o: ConvOpts) throws -> UInt64 {
        try callPublic(rl_convert_start(json(paths), json(o)), UInt64.self)
    }
}

enum Convert {
    /// Files being converted right now → progress 0…1 (drawn in the row's size column).
    static var live: [String: Double] = [:]

    /// Targets that open the sheet first; the rest start at once.
    static let withOptions: Set<String> = ["jpg", "png", "pdf", "proxy", "shrink", "pages_jpg", "pages_png", "pdf_pages", "speed", "denoise"]

    /// Targets that open a submenu of fixed choices instead of a sheet: (title, change to the options).
    static let choices: [String: [(String, (inout ConvOpts) -> Void)]] = [
        "light": [("До 1080p", { $0.height = 1080 }), ("До 720p — ще легше", { $0.height = 720 })],
        "pdf_shrink": [("Для пошти (фото 150 dpi)", { $0.pdf_level = "mail" }), ("Сильніше (фото 96 dpi)", { $0.pdf_level = "strong" })],
    ]

    static func remembered(_ target: String) -> ConvOpts {
        var o = (UserDefaults.standard.data(forKey: "convert.\(target)")).flatMap { try? JSONDecoder().decode(ConvOpts.self, from: $0) } ?? ConvOpts()
        o.target = target
        return o
    }

    static func remember(_ o: ConvOpts) {
        if let d = try? JSONEncoder().encode(o) { UserDefaults.standard.set(d, forKey: "convert.\(o.target)") }
    }

    /// «Перетворити ▸» with only the conversions that fit the selected kinds; nil when nothing fits.
    static func menuItem(for urls: [URL], window: @escaping () -> NSWindow?, start: @escaping ([URL], ConvOpts) -> Void) -> NSMenuItem? {
        let files = urls.filter { !$0.hasDirectoryPath }
        let targets = Core.convertTargets(files.map(\.path))
        guard !targets.isEmpty else { return nil }
        let sub = NSMenu()
        let hasVideo = files.contains { Convert.videoExts.contains($0.pathExtension.lowercased()) }
        var sound: NSMenu?
        var tracks: NSMenu?
        var group = targets[0].group
        func count(_ t: ConvTarget) -> String { t.count < files.count ? "  (\(t.count) з \(files.count))" : "" }
        func run(_ t: ConvTarget, _ change: ((inout ConvOpts) -> Void)? = nil) {
            var o = remembered(t.id)
            change?(&o)
            if withOptions.contains(t.id), let w = window() {
                ask(t, files: t.count, options: o, in: w, urls: files) { o in remember(o); start(files, o) }
            } else {
                remember(o)
                start(files, o)
            }
        }
        for t in targets {
            if t.group != group {
                if !(t.group == "audio" && sound != nil) { sub.addItem(.separator()) }
                group = t.group
            }
            if t.group == "audio" {
                // «Витягти звук ▸ MP3 / WAV / Як є» (for sound files: «Звук у ▸»)
                if sound == nil {
                    let m = NSMenu()
                    let item = NSMenuItem(title: hasVideo ? "Витягти звук" : "Звук у", action: nil, keyEquivalent: "")
                    item.submenu = m
                    sub.addItem(item)
                    sound = m
                }
                let short = t.title.replacingOccurrences(of: "Звук у ", with: "").replacingOccurrences(of: "Звук як є", with: "Як є")
                sound?.addItem(ClosureItem(title: short + count(t), key: "") { run(t) })
                continue
            }
            if t.group == "stems" {
                if tracks == nil {
                    let m = NSMenu()
                    let item = NSMenuItem(title: "Доріжки", action: nil, keyEquivalent: "")
                    item.submenu = m
                    sub.addItem(item)
                    tracks = m
                }
                tracks?.addItem(ClosureItem(title: t.title + count(t), key: "") { run(t) })
                continue
            }
            if let opts = choices[t.id] {
                let m = NSMenu()
                for (title, change) in opts { m.addItem(ClosureItem(title: title, key: "") { run(t, change) }) }
                let item = NSMenuItem(title: t.title + count(t), action: nil, keyEquivalent: "")
                item.submenu = m
                sub.addItem(item)
                continue
            }
            var title = t.title
            if t.id == "pdf_pages" { title = "Сторінки" }
            if withOptions.contains(t.id) { title += "…" }
            sub.addItem(ClosureItem(title: title + count(t), key: "") { run(t) })
        }
        let item = NSMenuItem(title: "Перетворити", action: nil, keyEquivalent: "")
        item.submenu = sub
        return item
    }

    static let videoExts: Set<String> = ["mov", "mp4", "m4v", "mxf", "mkv", "avi", "mts", "m2ts", "webm", "mpg", "mpeg", "3gp", "insv", "lrv", "hevc"]

    // MARK: sheet

    private static let sides: [(String, UInt32)] = [("Без зменшення", 0), ("4096 px", 4096), ("3000 px", 3000), ("2048 px", 2048),
                                                     ("1920 px", 1920), ("1280 px", 1280), ("1024 px", 1024)]

    static func ask(_ t: ConvTarget, files: Int, options: ConvOpts, in window: NSWindow, urls: [URL] = [], done: @escaping (ConvOpts) -> Void) {
        var o = options
        let a = NSAlert()
        let what = t.id == "pdf_pages" ? "Сторінки PDF" : t.title.replacingOccurrences(of: "…", with: "")
        a.messageText = files == 1 || t.id == "pdf" ? what : "\(what): \(files) \(plural(files))"
        a.informativeText = t.id.hasPrefix("pages")
            ? "Сторінки ляжуть у нову теку поруч з PDF. Оригінал не зміниться."
            : t.id == "pdf" ? "Фото й PDF підуть у тому порядку, як у панелі. Оригінали не зміняться."
            : "Готове ляже поруч з оригіналом. Оригінал не зміниться."
        a.addButton(withTitle: t.id == "pdf" ? "Зібрати" : t.id == "shrink" ? "Стиснути" : t.id == "pdf_pages" ? "Зробити" : "Перетворити")
        a.addButton(withTitle: "Скасувати")

        var rows: [[NSView]] = []
        let quality = NSSlider(value: Double(o.quality), minValue: 10, maxValue: 100, target: nil, action: nil)
        let qLabel = label("\(o.quality) %", T.digits(11.5), T.fg2)
        quality.widthAnchor.constraint(equalToConstant: 180).isActive = true
        let qBox = NSStackView(views: [quality, qLabel])
        let side = NSPopUpButton()
        side.addItems(withTitles: sides.map(\.0))
        side.selectItem(at: sides.firstIndex { $0.1 == o.max_side } ?? 0)
        let proxy = NSPopUpButton()
        proxy.addItems(withTitles: ["ProRes Proxy, до 1080p (.mov)", "H.264, 720p (.mp4)"])
        proxy.selectItem(at: o.proxy == "h264" ? 1 : 0)
        let dpi = NSPopUpButton()
        dpi.addItems(withTitles: ["72 dpi — для екрана", "150 dpi — звичайно", "300 dpi — для друку"])
        dpi.selectItem(at: o.dpi <= 72 ? 0 : (o.dpi >= 300 ? 2 : 1))

        // «Стиснути, щоб влізло»: quick sizes, own number, optional trim
        let mb = NSTextField(string: String(o.mb))
        mb.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let presets = NSSegmentedControl(labels: ["Пошта — 25 МБ", "50 МБ", "100 МБ"], trackingMode: .selectOne, target: nil, action: nil)
        calmSegments(presets)
        presets.selectedSegment = [25, 50, 100].firstIndex(of: Int(o.mb)) ?? -1
        let presetTarget = PresetTarget(field: mb, values: [25, 50, 100])
        presets.target = presetTarget
        presets.action = #selector(PresetTarget.picked(_:))
        let mbBox = NSStackView(views: [mb, label("МБ", T.ui(11.5), T.fg2)])
        let fromF = NSTextField(string: o.from > 0 ? clock(o.from) : "")
        let toF = NSTextField(string: o.to > 0 ? clock(o.to) : "")
        for f in [fromF, toF] { f.widthAnchor.constraint(equalToConstant: 72).isActive = true }
        fromF.placeholderString = "початок"
        toF.placeholderString = "кінець"
        let trimBox = NSStackView(views: [fromF, label("до", T.ui(11.5), T.fg2), toF, label("хв:с — порожньо = все відео", T.ui(11.5), T.muted)])

        // «Зібрати в один PDF»: name, page look, picture quality
        let nameF = NSTextField(string: defaultPdfName(urls))
        nameF.widthAnchor.constraint(equalToConstant: 240).isActive = true
        let page = NSPopUpButton()
        page.addItems(withTitles: ["Сторінка за розміром фото", "A4 з полями"])
        page.selectItem(at: o.page == "a4" ? 1 : 0)

        // «Сторінки»
        let pagesF = NSTextField(string: "")
        pagesF.placeholderString = "1-3, 7"
        pagesF.widthAnchor.constraint(equalToConstant: 160).isActive = true
        let mode = NSPopUpButton()
        mode.addItems(withTitles: ["Залишити лише ці", "Прибрати ці", "Повернути ці на 90°"])
        mode.selectItem(at: ["keep", "drop", "rotate"].firstIndex(of: o.pages_mode) ?? 0)

        // «Змінити швидкість»: mode, presets, own number, the new length of a single track
        let tone = NSSegmentedControl(labels: ["Тон той самий", "Тон разом зі швидкістю"], trackingMode: .selectOne, target: nil, action: nil)
        calmSegments(tone)
        tone.selectedSegment = o.shift_pitch ? 1 : 0
        let speeds = NSSegmentedControl(labels: speedPresets.map { speedLabel($0) + "×" }, trackingMode: .selectOne, target: nil, action: nil)
        calmSegments(speeds)
        let speedF = NSTextField(string: speedLabel(o.speed))
        speedF.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let speedBox = NSStackView(views: [speedF, label("×  (від 0,25 до 4)", T.ui(11.5), T.fg2)])
        let tracks = urls.filter { t.id == "speed" && Core.convertTargets([$0.path]).contains { $0.id == "speed" } }
        let seconds = tracks.count == 1 ? CMTimeGetSeconds(AVURLAsset(url: tracks[0]).duration) : 0
        let length = label("", T.digits(11.5), T.fg2)
        length.widthAnchor.constraint(equalToConstant: 160).isActive = true
        let speedTarget = SpeedTarget(field: speedF, presets: speeds, length: length, seconds: seconds)
        speeds.target = speedTarget
        speeds.action = #selector(SpeedTarget.picked(_:))
        speedF.delegate = speedTarget
        speedTarget.refresh()

        // «Прибрати шум»: how much of the cleaned voice
        let strength = NSSlider(value: Double(o.strength), minValue: 30, maxValue: 100, target: nil, action: nil)
        let sLabel = label("\(o.strength) %", T.digits(11.5), T.fg2)
        strength.widthAnchor.constraint(equalToConstant: 180).isActive = true
        let strengthTarget = QualityTarget(label: sLabel)
        strength.target = strengthTarget
        strength.action = #selector(QualityTarget.changed(_:))
        let strengthBox = NSStackView(views: [strength, sLabel])
        let slider = QualityTarget(label: qLabel)
        quality.target = slider
        quality.action = #selector(QualityTarget.changed(_:))
        switch t.id {
        case "jpg": rows = [[label("Якість JPG"), qBox], [label("Довша сторона"), side]]
        case "pdf": rows = [[label("Назва"), nameF], [label("Сторінки"), page], [label("Якість фото"), qBox]]
        case "png": rows = [[label("Довша сторона"), side]]
        case "pages_jpg": rows = [[label("Чіткість"), dpi], [label("Якість JPG"), qBox]]
        case "pages_png": rows = [[label("Чіткість"), dpi]]
        case "proxy": rows = [[label("Формат"), proxy]]
        case "shrink": rows = [[label("Швидко"), presets], [label("Не більше"), mbBox], [label("Лише шматок з"), trimBox]]
        case "pdf_pages": rows = [[label("Номери"), pagesF], [label("Що зробити"), mode]]
        case "denoise": rows = [[label("Сила"), strengthBox], [label(""), label("менше — лишається трохи оригіналу, голос природніший", T.ui(11.5), T.muted)]]
        case "speed":
            rows = [[label("Режим"), tone], [label("Швидкість"), speeds], [label("Своя"), speedBox]]
            if seconds.isFinite, seconds > 0 { rows.append([label("Тривалість"), length]) }
        default: break
        }
        rows = rows.map { r in r.enumerated().map { i, v in
            if i == 0, let l = v as? NSTextField { l.font = T.ui(13); l.textColor = T.fg2 }
            return v
        } }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.frame = NSRect(origin: .zero, size: grid.fittingSize)
        a.accessoryView = grid
        if t.id == "shrink" { a.window.initialFirstResponder = mb }
        if t.id == "pdf" { a.window.initialFirstResponder = nameF }
        if t.id == "pdf_pages" { a.window.initialFirstResponder = pagesF }
        if t.id == "speed" { a.window.initialFirstResponder = speedF }
        a.beginSheetModal(for: window) { r in
            withExtendedLifetime((slider, presetTarget, speedTarget, strengthTarget)) {}
            guard r == .alertFirstButtonReturn else { return }
            o.quality = UInt8(quality.integerValue)
            o.max_side = sides[max(0, side.indexOfSelectedItem)].1
            o.proxy = proxy.indexOfSelectedItem == 1 ? "h264" : "prores"
            o.dpi = [72, 150, 300][max(0, dpi.indexOfSelectedItem)]
            switch t.id {
            case "shrink":
                let v = UInt32(mb.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ".").first ?? "") ?? 0
                guard v > 0, let f = parseClock(fromF.stringValue), let e = parseClock(toF.stringValue), e == 0 || e > f else { NSSound.beep(); return }
                o.mb = v
                o.from = f
                o.to = e
            case "pdf":
                o.name = nameF.stringValue.trimmingCharacters(in: .whitespaces)
                o.page = page.indexOfSelectedItem == 1 ? "a4" : "photo"
            case "pdf_pages":
                let spec = pagesF.stringValue.trimmingCharacters(in: .whitespaces)
                guard !spec.isEmpty else { NSSound.beep(); return }
                o.pages = spec
                o.pages_mode = ["keep", "drop", "rotate"][max(0, mode.indexOfSelectedItem)]
            case "denoise":
                o.strength = UInt8(strength.integerValue)
            case "speed":
                guard let k = parseSpeed(speedF.stringValue) else { NSSound.beep(); return }
                o.speed = k
                o.shift_pitch = tone.selectedSegment == 1
            default: break
            }
            done(o)
        }
    }

    static let speedPresets: [Double] = [0.5, 0.75, 0.9, 1.1, 1.25, 1.5, 2]

    /// "1,25", "1.25×" → 1.25; nil outside 0,25…4 or for 1 (nothing to change).
    static func parseSpeed(_ t: String) -> Double? {
        let t = t.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: CharacterSet(charactersIn: " ×xх"))
        guard let v = Double(t), v >= 0.25, v <= 4, abs(v - 1) >= 0.001 else { return nil }
        return v
    }

    static func speedLabel(_ k: Double) -> String {
        var t = String(format: "%.3f", k)
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return t.replacingOccurrences(of: ".", with: ",")
    }

    /// The name a joined PDF gets unless changed: the file's own for one, the folder's for several.
    static func defaultPdfName(_ urls: [URL]) -> String {
        if urls.count == 1 { return urls[0].deletingPathExtension().lastPathComponent }
        return urls.first?.deletingLastPathComponent().lastPathComponent ?? "" // empty → the core takes the folder's name
    }

    /// "1:20", "80", "1:02:03" → seconds; empty → 0; nil when it is not a time.
    static func parseClock(_ t: String) -> Double? {
        let t = t.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if t.isEmpty { return 0 }
        var total = 0.0
        for part in t.split(separator: ":", omittingEmptySubsequences: false) {
            guard let v = Double(part.trimmingCharacters(in: .whitespaces)), v >= 0 else { return nil }
            total = total * 60 + v
        }
        return total
    }

    static func clock(_ s: Double) -> String {
        let n = Int(s.rounded())
        return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) : String(format: "%d:%02d", n / 60, n % 60)
    }

    static func plural(_ n: Int) -> String {
        let (d, h) = (n % 10, n % 100)
        if d == 1 && h != 11 { return "файл" }
        if (2...4).contains(d) && !(12...14).contains(h) { return "файли" }
        return "файлів"
    }
}

private final class PresetTarget: NSObject {
    let field: NSTextField
    let values: [Int]
    init(field: NSTextField, values: [Int]) { self.field = field; self.values = values }
    @objc func picked(_ s: NSSegmentedControl) { if values.indices.contains(s.selectedSegment) { field.stringValue = String(values[s.selectedSegment]) } }
}

private final class SpeedTarget: NSObject, NSTextFieldDelegate {
    let field: NSTextField
    let presets: NSSegmentedControl
    let length: NSTextField
    let seconds: Double
    init(field: NSTextField, presets: NSSegmentedControl, length: NSTextField, seconds: Double) {
        self.field = field; self.presets = presets; self.length = length; self.seconds = seconds
    }
    @objc func picked(_ s: NSSegmentedControl) {
        guard Convert.speedPresets.indices.contains(s.selectedSegment) else { return }
        field.stringValue = Convert.speedLabel(Convert.speedPresets[s.selectedSegment])
        refresh()
    }
    func controlTextDidChange(_ n: Notification) { refresh() }
    func refresh() {
        let k = Convert.parseSpeed(field.stringValue)
        presets.selectedSegment = k.flatMap { v in Convert.speedPresets.firstIndex { abs($0 - v) < 0.001 } } ?? -1
        guard seconds.isFinite, seconds > 0 else { return }
        length.stringValue = Convert.clock(seconds) + " → " + (k.map { Convert.clock(seconds / $0) } ?? "—")
    }
}

private final class QualityTarget: NSObject {
    let label: NSTextField
    init(label: NSTextField) { self.label = label }
    @objc func changed(_ s: NSSlider) { label.stringValue = "\(s.integerValue) %" }
}

/// `--selftest`: a PNG through the bridge into JPG next to it; the original stays the same.
func convertSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("перетворення")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let src = dir.appendingPathComponent("знімок.png")
    let img = NSImage(size: NSSize(width: 64, height: 48))
    img.lockFocus(); T.accent.setFill(); NSRect(x: 0, y: 0, width: 64, height: 48).fill(); img.unlockFocus()
    let rep = img.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
    try? rep?.representation(using: .png, properties: [:])?.write(to: src)
    let before = try? Data(contentsOf: src)
    let menu = Core.convertTargets([src.path, dir.appendingPathComponent("нотатки.txt").path]).map(\.id)
    var state = "—"
    if let id = try? Core.convert([src.path], ConvOpts(target: "jpg")) {
        var s = try? Core.status(id)
        let until = Date().addingTimeInterval(20)
        while s?.finished != true, Date() < until { usleep(20_000); s = try? Core.status(id) }
        state = s?.state ?? "—"
    }
    let out = dir.appendingPathComponent("знімок.jpg")
    let jpeg = (try? Data(contentsOf: out))?.prefix(3) == Data([0xFF, 0xD8, 0xFF])
    let video = Core.convertTargets([dir.appendingPathComponent("кліп.mov").path]).map(\.id)
    let movie = Convert.menuItem(for: [dir.appendingPathComponent("кліп.mov")], window: { nil }, start: { _, _ in })?.submenu
    let titles = movie?.items.map(\.title) ?? []
    check("перетворення T25: меню за задачами",
          video == ["light", "shrink", "mp3", "wav", "audio_copy", "text"] && titles.contains("Полегшити") && titles.contains("Витягти звук")
              && titles.contains("У текст (.txt і .srt)") && !titles.contains { $0.hasPrefix("Проксі") },
          "\(titles.joined(separator: " · "))")
    let track = Convert.menuItem(for: [dir.appendingPathComponent("трек.mp3")], window: { nil }, start: { _, _ in })?.submenu
    let trackTitles = track?.items.map(\.title) ?? []
    check("швидкість T31: пункт лише для аудіо",
          trackTitles.contains("Змінити швидкість…") && !titles.contains("Змінити швидкість…")
              && Convert.parseSpeed("1,07×") == 1.07 && Convert.parseSpeed("1") == nil && Convert.parseSpeed("9") == nil,
          trackTitles.joined(separator: " · "))
    let stemTitles = track?.items.first { $0.title == "Доріжки" }?.submenu?.items.map(\.title) ?? []
    check("доріжки T32: голос, мінус, барабани, шум",
          stemTitles == ["Голос окремо", "Мінус (без голосу)", "Барабани + решта (2 файли)"] && trackTitles.contains("Прибрати шум з голосу…"),
          (stemTitles + trackTitles).joined(separator: " · "))
    check("перетворення: PNG → JPG через міст", menu == ["jpg", "png", "pdf"] && state == "done" && jpeg && (try? Data(contentsOf: src)) == before,
          "меню \(menu.joined(separator: ",")), \(state)")
}

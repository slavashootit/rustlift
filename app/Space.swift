// «Місце на дисках»: a treemap of any catalogued disk (unplugged too) and, for the Mac's own disk,
// a list of heavy media to move elsewhere with the ordinary verified move job.
import AppKit

struct SpaceItem: Decodable, Hashable {
    let name: String
    let path: String
    let is_dir: Bool
    let size: UInt64
    let files: UInt32
    let mtime: Int64
    let kind: String
}

struct SpaceCrumb: Decodable { let name: String; let path: String }

struct SpaceShare: Decodable { let kind: String; let bytes: UInt64 }

struct SpaceTree: Decodable {
    let uuid: String
    let volume: String
    let scanned_at: Int64
    let path: String
    let root: String
    let crumbs: [SpaceCrumb]
    let size: UInt64
    let files: UInt32
    let dist: [SpaceShare]
    let children: [SpaceItem]
    let rest_count: Int
    let rest_size: UInt64
    let millis: Double
}

struct SpaceAdvice: Decodable { let items: [SpaceItem]; let count: Int; let total: UInt64 }

extension Core {
    static func spaceTree(uuid: String, path: String, limit: UInt32 = 160) throws -> SpaceTree {
        try callPublic(rl_space_tree(uuid, path, limit), SpaceTree.self)
    }
    static func spaceAdvice(uuid: String, minMB: UInt32 = 50, limit: UInt32 = 400) throws -> SpaceAdvice {
        try callPublic(rl_space_advice(uuid, minMB, limit), SpaceAdvice.self)
    }
}

enum Kinds {
    static let names = ["video": "відео", "photo": "фото", "audio": "аудіо", "project": "проєкти", "archive": "архіви", "other": "інше"]
    static func color(_ k: String) -> NSColor {
        switch k {
        case "video": return T.accent
        case "photo": return NSColor(hex: 0x6f8f8c)
        case "audio": return NSColor(hex: 0x86789e)
        case "project": return NSColor(hex: 0x6f8a5f)
        case "archive": return NSColor(hex: 0x9a7560)
        default: return NSColor(hex: 0x4a4b50)
        }
    }
}

// MARK: treemap

final class Treemap: NSView {
    struct Cell { let rect: NSRect; let item: SpaceItem? }
    var items: [SpaceItem] = [] { didSet { relayout() } }
    var rest: (count: Int, size: UInt64) = (0, 0) { didSet { relayout() } }
    var onOpen: ((SpaceItem) -> Void)?
    var onReveal: ((SpaceItem) -> Void)?
    var onUp: (() -> Void)?
    var onHover: ((SpaceItem?) -> Void)?
    private var cells: [Cell] = []
    private var hover: Int? { didSet { if hover != oldValue { needsDisplay = true; onHover?(hover.flatMap { cells[$0].item }) } } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); relayout() }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }

    private func relayout() {
        var weights: [(Double, SpaceItem?)] = items.filter { $0.size > 0 }.map { (Double($0.size), $0) }
        if rest.size > 0 { weights.append((Double(rest.size), nil)) }
        cells = Treemap.squarify(weights, in: bounds.insetBy(dx: 1, dy: 1)).map { Cell(rect: $0.0, item: $0.1) }
        hover = nil
        needsDisplay = true
    }

    /// Squarified treemap (Bruls, Huizing, van Wijk): rows laid along the short side keep cells close to square.
    static func squarify(_ input: [(Double, SpaceItem?)], in rect: NSRect) -> [(NSRect, SpaceItem?)] {
        let total = input.reduce(0) { $0 + $1.0 }
        guard total > 0, rect.width > 1, rect.height > 1 else { return [] }
        let scale = Double(rect.width * rect.height) / total
        var rest = input.map { ($0.0 * scale, $0.1) }
        var out: [(NSRect, SpaceItem?)] = []
        var r = rect
        func worst(_ row: [Double], _ side: Double) -> Double {
            let s = row.reduce(0, +), mx = row.max() ?? 0, mn = row.min() ?? 0
            guard s > 0, mn > 0 else { return .infinity }
            return max(side * side * mx / (s * s), (s * s) / (side * side * mn))
        }
        while !rest.isEmpty {
            let side = Double(min(r.width, r.height))
            var row: [(Double, SpaceItem?)] = [rest.removeFirst()]
            while let next = rest.first, worst(row.map(\.0) + [next.0], side) <= worst(row.map(\.0), side) {
                row.append(rest.removeFirst())
            }
            let sum = row.reduce(0) { $0 + $1.0 }
            if r.width >= r.height {
                let w = CGFloat(sum / Double(r.height))
                var y = r.minY
                for (a, it) in row {
                    let h = CGFloat(a) / w
                    out.append((NSRect(x: r.minX, y: y, width: w, height: h), it)); y += h
                }
                r = NSRect(x: r.minX + w, y: r.minY, width: max(r.width - w, 0), height: r.height)
            } else {
                let h = CGFloat(sum / Double(r.width))
                var x = r.minX
                for (a, it) in row {
                    let w = CGFloat(a) / h
                    out.append((NSRect(x: x, y: r.minY, width: w, height: h), it)); x += w
                }
                r = NSRect(x: r.minX, y: r.minY + h, width: r.width, height: max(r.height - h, 0))
            }
        }
        return out
    }

    override func draw(_ dirty: NSRect) {
        T.bg.setFill(); bounds.fill()
        for (i, c) in cells.enumerated() {
            let box = c.rect.insetBy(dx: 1, dy: 1)
            guard box.width > 0.5, box.height > 0.5 else { continue }
            let base = c.item.map { Kinds.color($0.kind) } ?? T.track
            let alpha: CGFloat = c.item == nil ? 1 : (c.item!.is_dir ? 0.55 : 0.85)
            base.withAlphaComponent(alpha * (hover == i ? 1 : 0.8)).setFill()
            NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            if hover == i {
                T.fg.setStroke()
                let p = NSBezierPath(roundedRect: box.insetBy(dx: 0.75, dy: 0.75), xRadius: 3, yRadius: 3); p.lineWidth = 1.5; p.stroke()
            }
            guard box.width > 56, box.height > 30 else { continue }
            let dark = c.item?.kind == "video" && !(c.item?.is_dir ?? true)
            let fg = dark ? T.onAccent : T.fg
            let title = c.item.map { ($0.is_dir ? "▸ " : "") + $0.name } ?? "ще \(rest.count)"
            let size = T.size(c.item?.size ?? rest.size)
            let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingMiddle
            (title as NSString).draw(in: NSRect(x: box.minX + 7, y: box.minY + 6, width: box.width - 14, height: 17),
                                     withAttributes: [.font: T.ui(11.5, .medium), .foregroundColor: fg, .paragraphStyle: para])
            if box.height > 44 {
                (size as NSString).draw(at: NSPoint(x: box.minX + 7, y: box.minY + 23),
                                        withAttributes: [.font: T.digits(11.5), .foregroundColor: fg.withAlphaComponent(0.75)])
            }
        }
        if cells.isEmpty {
            ("Порожньо" as NSString).draw(at: NSPoint(x: 20, y: 20), withAttributes: [.font: T.ui(13), .foregroundColor: T.muted])
        }
    }

    private func index(at e: NSEvent) -> Int? {
        let p = convert(e.locationInWindow, from: nil)
        return cells.firstIndex { $0.rect.contains(p) }
    }
    override func mouseMoved(with e: NSEvent) { hover = index(at: e) }
    override func mouseExited(with e: NSEvent) { hover = nil }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard let i = index(at: e), let it = cells[i].item else { return }
        if e.clickCount >= 2 { onReveal?(it) } else if it.is_dir { onOpen?(it) }
    }
    override func keyDown(with e: NSEvent) {
        let up = e.keyCode == 51 || (e.keyCode == 126 && e.modifierFlags.contains(.command))
        if up { onUp?() } else { super.keyDown(with: e) }
    }
}

// MARK: window

final class SpaceWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    weak var app: AppDelegate?
    private var uuid = ""
    private var path = ""
    private var tree: SpaceTree?
    private var advice: SpaceAdvice?
    private var checked: Set<String> = []
    /// Files from 500 MB start ticked — once per disk. After a move or a delete nothing ticks itself: with a delete button
    /// next to it, a selection the user did not make must not appear.
    private var autoPick = true
    private var waitTimer: Timer?

    private let tabs = NSStackView()
    private let info = label("", T.ui(13), T.fg2)
    private let norm = label("", T.ui(13, .medium), T.accent)
    private let crumbs = NSStackView()
    private let map = Treemap()
    private let hoverL = label("", T.digits(11.5), T.muted)
    private let legend = NSStackView()
    private let side = NSView()
    private var sideWidth: NSLayoutConstraint!
    private let sideSub = label("", T.ui(11.5), T.muted)
    private let table = NSTableView()
    private let pickedL = label("", T.ui(11.5), T.fg2)
    private let destL = label("", T.ui(11.5), T.muted)
    private let moveBtn = NSButton(title: "Перенести", target: nil, action: nil)
    private let deleteBtn = Hit()
    private let deleteL = label("Видалити…", T.digits(13, .medium), T.bad)

    convenience init(app: AppDelegate) {
        let w = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "Місце на дисках"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 860, height: 520)
        self.init(window: w)
        self.app = app
        build()
        w.center()
    }

    var systemUUID: String? { app?.sidebar.volumes.first { $0.path == "/" }.map(key) }
    private func key(_ v: Volume) -> String { v.uuid.isEmpty ? "name:\(v.name)" : v.uuid }
    private func volume(for uuid: String) -> Volume? { app?.sidebar.volumes.first { key($0) == uuid } }

    // MARK: layout

    private func build() {
        let root = Fill(T.bg)
        window!.contentView = root
        let top = Fill(T.chrome)
        tabs.orientation = .horizontal; tabs.spacing = 6; tabs.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(tabs)
        let topLine = Fill(T.line)
        crumbs.orientation = .horizontal; crumbs.spacing = 2; crumbs.translatesAutoresizingMaskIntoConstraints = false
        map.translatesAutoresizingMaskIntoConstraints = false
        map.onOpen = { [weak self] it in self?.open(it.path) }
        map.onUp = { [weak self] in self?.up() }
        map.onReveal = { [weak self] it in self?.reveal(it) }
        map.onHover = { [weak self] it in self?.showHover(it) }
        legend.orientation = .horizontal; legend.spacing = 14; legend.translatesAutoresizingMaskIntoConstraints = false
        for v in [info, norm, hoverL] { v.lineBreakMode = .byTruncatingMiddle }
        hoverL.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        buildSide()
        [top, topLine, info, norm, crumbs, map, legend, hoverL, side].forEach(root.addSubview)
        sideWidth = side.widthAnchor.constraint(equalToConstant: 400)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: root.topAnchor), top.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            top.trailingAnchor.constraint(equalTo: root.trailingAnchor), top.heightAnchor.constraint(equalToConstant: 64),
            tabs.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 84), tabs.bottomAnchor.constraint(equalTo: top.bottomAnchor, constant: -10),
            tabs.trailingAnchor.constraint(lessThanOrEqualTo: top.trailingAnchor, constant: -16),
            topLine.topAnchor.constraint(equalTo: top.bottomAnchor), topLine.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topLine.trailingAnchor.constraint(equalTo: root.trailingAnchor), topLine.heightAnchor.constraint(equalToConstant: 1),
            info.topAnchor.constraint(equalTo: topLine.bottomAnchor, constant: 12), info.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            norm.firstBaselineAnchor.constraint(equalTo: info.firstBaselineAnchor), norm.leadingAnchor.constraint(equalTo: info.trailingAnchor, constant: 14),
            norm.trailingAnchor.constraint(lessThanOrEqualTo: side.leadingAnchor, constant: -12),
            crumbs.topAnchor.constraint(equalTo: info.bottomAnchor, constant: 8), crumbs.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            crumbs.trailingAnchor.constraint(lessThanOrEqualTo: side.leadingAnchor, constant: -12),
            map.topAnchor.constraint(equalTo: crumbs.bottomAnchor, constant: 8), map.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            map.trailingAnchor.constraint(equalTo: side.leadingAnchor, constant: -10),
            legend.topAnchor.constraint(equalTo: map.bottomAnchor, constant: 8), legend.leadingAnchor.constraint(equalTo: map.leadingAnchor, constant: 4),
            legend.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            hoverL.centerYAnchor.constraint(equalTo: legend.centerYAnchor), hoverL.leadingAnchor.constraint(greaterThanOrEqualTo: legend.trailingAnchor, constant: 16),
            hoverL.trailingAnchor.constraint(equalTo: map.trailingAnchor),
            side.topAnchor.constraint(equalTo: topLine.bottomAnchor), side.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            side.trailingAnchor.constraint(equalTo: root.trailingAnchor), sideWidth,
        ])
    }

    private func buildSide() {
        side.translatesAutoresizingMaskIntoConstraints = false
        side.wantsLayer = true
        side.layer?.backgroundColor = T.chrome.cgColor
        let border = Fill(T.line)
        let title = label("Винести з Мака", T.ui(15, .semibold), T.fg)
        sideSub.maximumNumberOfLines = 2; sideSub.lineBreakMode = .byWordWrapping
        let col = NSTableColumn(identifier: .init("c")); col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.backgroundColor = T.chrome
        table.rowHeight = 40
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .none
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(revealAdvice)
        let scroll = NSScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.autohidesScrollers = true
        let all = Hit(); all.hoverColor = T.hover
        let allL = label("усі / жодного", T.ui(11.5), T.fg2); all.addSubview(allL)
        all.onClick = { [weak self] in self?.toggleAll() }
        let change = Hit(); change.hoverColor = T.hover
        let changeL = label("Змінити…", T.ui(11.5), T.accent); change.addSubview(changeL)
        change.onClick = { [weak self] in self?.chooseDest() }
        pickedL.maximumNumberOfLines = 2; pickedL.lineBreakMode = .byWordWrapping
        destL.lineBreakMode = .byTruncatingHead
        moveBtn.bezelStyle = .rounded; moveBtn.controlSize = .large; moveBtn.keyEquivalent = "\r"
        moveBtn.translatesAutoresizingMaskIntoConstraints = false
        moveBtn.target = self; moveBtn.action = #selector(moveChecked)
        moveBtn.bezelColor = T.accent
        // Quieter than «Перенести»: an outline, not a filled button. The dangerous step is behind the sheet's hold button.
        deleteBtn.wantsLayer = true
        deleteBtn.layer?.cornerRadius = 8
        deleteBtn.layer?.borderWidth = 1
        deleteBtn.layer?.borderColor = T.bad.withAlphaComponent(0.55).cgColor
        deleteBtn.radius = 8
        deleteBtn.hoverColor = T.bad.withAlphaComponent(0.14)
        deleteBtn.springy = true
        deleteBtn.toolTip = "Назавжди (утриманням) або в Смітник — спитає"
        deleteBtn.onClick = { [weak self] in self?.askDelete() }
        deleteBtn.addSubview(deleteL)
        let foot = label("Перенесення — копія зі звіркою, оригінал зникає лише після успіху; ⌘Z у головному вікні повертає. Видалення спершу спитає.", T.ui(10.5), T.off)
        foot.maximumNumberOfLines = 3; foot.lineBreakMode = .byWordWrapping
        [border, title, sideSub, all, scroll, pickedL, destL, change, moveBtn, deleteBtn, foot].forEach(side.addSubview)
        let pad: CGFloat = 18
        NSLayoutConstraint.activate([
            border.topAnchor.constraint(equalTo: side.topAnchor), border.bottomAnchor.constraint(equalTo: side.bottomAnchor),
            border.leadingAnchor.constraint(equalTo: side.leadingAnchor), border.widthAnchor.constraint(equalToConstant: 1),
            title.topAnchor.constraint(equalTo: side.topAnchor, constant: 14), title.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: pad),
            sideSub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4), sideSub.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            sideSub.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            all.topAnchor.constraint(equalTo: sideSub.bottomAnchor, constant: 6), all.leadingAnchor.constraint(equalTo: title.leadingAnchor, constant: -6),
            allL.leadingAnchor.constraint(equalTo: all.leadingAnchor, constant: 6), allL.trailingAnchor.constraint(equalTo: all.trailingAnchor, constant: -6),
            allL.topAnchor.constraint(equalTo: all.topAnchor, constant: 3), allL.bottomAnchor.constraint(equalTo: all.bottomAnchor, constant: -3),
            scroll.topAnchor.constraint(equalTo: all.bottomAnchor, constant: 6), scroll.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            pickedL.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12), pickedL.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            pickedL.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            destL.topAnchor.constraint(equalTo: pickedL.bottomAnchor, constant: 8), destL.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            destL.trailingAnchor.constraint(lessThanOrEqualTo: change.leadingAnchor, constant: -8),
            change.centerYAnchor.constraint(equalTo: destL.centerYAnchor), change.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad + 6),
            changeL.leadingAnchor.constraint(equalTo: change.leadingAnchor, constant: 6), changeL.trailingAnchor.constraint(equalTo: change.trailingAnchor, constant: -6),
            changeL.topAnchor.constraint(equalTo: change.topAnchor, constant: 3), changeL.bottomAnchor.constraint(equalTo: change.bottomAnchor, constant: -3),
            moveBtn.topAnchor.constraint(equalTo: destL.bottomAnchor, constant: 12), moveBtn.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            moveBtn.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            deleteBtn.topAnchor.constraint(equalTo: moveBtn.bottomAnchor, constant: 8), deleteBtn.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            deleteBtn.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad), deleteBtn.heightAnchor.constraint(equalToConstant: 30),
            deleteL.centerXAnchor.constraint(equalTo: deleteBtn.centerXAnchor), deleteL.centerYAnchor.constraint(equalTo: deleteBtn.centerYAnchor),
            foot.topAnchor.constraint(equalTo: deleteBtn.bottomAnchor, constant: 10), foot.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            foot.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -pad),
            foot.bottomAnchor.constraint(equalTo: side.bottomAnchor, constant: -14),
        ])
        destL.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    // MARK: data

    func show(uuid wanted: String? = nil) {
        let cats = Core.indexStatus().filter { $0.files > 0 }
        let pick = wanted.flatMap { w in cats.first { $0.uuid == w } }?.uuid
            ?? (cats.contains { $0.uuid == uuid } ? uuid : nil)
            ?? systemUUID.flatMap { s in cats.first { $0.uuid == s }?.uuid }
            ?? cats.first?.uuid
        rebuildTabs(cats)
        window?.makeKeyAndOrderFront(nil)
        guard let pick else { info.stringValue = "Ще немає жодного каталогу — дочекайся індексації дисків."; return }
        select(pick)
    }

    private func rebuildTabs(_ cats: [IndexStatus]) {
        tabs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let order = cats.sorted { ($0.uuid == systemUUID ? 0 : 1, $0.name) < ($1.uuid == systemUUID ? 0 : 1, $1.name) }
        for c in order {
            let v = volume(for: c.uuid)
            let online = v?.online ?? false
            let h = Hit()
            h.baseColor = c.uuid == uuid ? T.selSide : .clear
            h.hoverColor = T.hover
            h.onClick = { [weak self] in self?.select(c.uuid) }
            let ic = symbol(v?.path == "/" ? "internaldrive" : "externaldrive", 12, online ? T.fg2 : T.off)
            let name = label(c.name.isEmpty ? "Диск" : c.name, T.ui(13, .medium), online ? T.fg : T.muted)
            let sub = label(online ? (v.map { "\(T.size($0.free)) вільно" } ?? "") : "у шухляді", T.ui(10.5), online ? T.muted : T.accent)
            [ic, name, sub].forEach(h.addSubview)
            NSLayoutConstraint.activate([
                h.heightAnchor.constraint(equalToConstant: 36),
                ic.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 10), ic.centerYAnchor.constraint(equalTo: h.centerYAnchor),
                name.leadingAnchor.constraint(equalTo: ic.trailingAnchor, constant: 7), name.topAnchor.constraint(equalTo: h.topAnchor, constant: 3),
                sub.leadingAnchor.constraint(equalTo: name.leadingAnchor), sub.topAnchor.constraint(equalTo: name.bottomAnchor),
                name.trailingAnchor.constraint(lessThanOrEqualTo: h.trailingAnchor, constant: -12),
                sub.trailingAnchor.constraint(lessThanOrEqualTo: h.trailingAnchor, constant: -12),
                h.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),
            ])
            tabs.addArrangedSubview(h)
        }
    }

    private func select(_ id: String) {
        if id != uuid { uuid = id; path = ""; checked = [] ; advice = nil; autoPick = true }
        rebuildTabs(Core.indexStatus().filter { $0.files > 0 })
        let isSystem = id == systemUUID
        sideWidth.constant = isSystem ? 400 : 0
        side.isHidden = !isSystem
        if isSystem { loadAdvice() }
        load()
    }

    private func load() {
        do {
            tree = try Core.spaceTree(uuid: uuid, path: path)
        } catch {
            tree = nil
            info.stringValue = error.localizedDescription
            map.items = []; return
        }
        guard let t = tree else { return }
        path = t.path
        map.rest = (t.rest_count, t.rest_size)
        map.items = t.children
        let v = volume(for: uuid)
        var parts: [String] = [t.volume]
        if let v, v.online, v.total > 0 {
            parts.append("зайнято \(T.size(v.total - min(v.free, v.total))) з \(T.size(v.total)) · вільно \(T.size(v.free))")
        } else {
            parts.append("у шухляді · каталог від \(T.dateFmt.string(from: Date(timeIntervalSince1970: TimeInterval(t.scanned_at))))")
        }
        parts.append("тут \(T.size(t.size)) у \(count(UInt64(t.files))) файлах")
        info.stringValue = parts.joined(separator: "   ·   ")
        if let v, v.path == "/", v.online {
            let goal: UInt64 = 100_000_000_000
            norm.stringValue = v.free < goal ? "до норми 100 ГБ вільних бракує \(T.size(goal - v.free))" : "норма 100 ГБ вільних ✓"
            norm.textColor = v.free < goal ? T.accent : T.ok
        } else { norm.stringValue = "" }
        rebuildCrumbs(t)
        rebuildLegend(t)
        showHover(nil)
    }

    private func rebuildCrumbs(_ t: SpaceTree) {
        crumbs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let steps: [(String, String)] = [(t.volume, "")] + t.crumbs.map { ($0.name, $0.path) }
        for (i, (name, p)) in steps.enumerated() {
            if i > 0 { crumbs.addArrangedSubview(label("›", T.ui(11.5), T.off)) }
            let h = Hit(); h.hoverColor = T.hover
            let l = label(name, T.ui(12.5, i == steps.count - 1 ? .semibold : .regular), i == steps.count - 1 ? T.fg : T.fg2)
            h.addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 6), l.trailingAnchor.constraint(equalTo: h.trailingAnchor, constant: -6),
                l.topAnchor.constraint(equalTo: h.topAnchor, constant: 3), l.bottomAnchor.constraint(equalTo: h.bottomAnchor, constant: -3),
            ])
            h.onClick = { [weak self] in self?.open(p) }
            crumbs.addArrangedSubview(h)
        }
    }

    private func rebuildLegend(_ t: SpaceTree) {
        legend.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for s in t.dist where s.bytes > 0 {
            let dot = Fill(Kinds.color(s.kind))
            dot.wantsLayer = true; dot.layer?.cornerRadius = 2
            dot.widthAnchor.constraint(equalToConstant: 9).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 9).isActive = true
            let l = label("\(Kinds.names[s.kind] ?? s.kind) \(T.size(s.bytes))", T.ui(11.5), T.fg2)
            let row = NSStackView(views: [dot, l]); row.spacing = 5
            legend.addArrangedSubview(row)
        }
    }

    private func showHover(_ it: SpaceItem?) {
        guard let it else { hoverL.stringValue = "клік — всередину · ⌫ — вгору · 2×клік — у панелі"; return }
        let n = it.is_dir ? " · \(count(UInt64(it.files))) файлів" : ""
        hoverL.stringValue = "\(it.name) — \(T.size(it.size))\(n) · \(T.dayFmt.string(from: Date(timeIntervalSince1970: TimeInterval(it.mtime))))"
    }

    private func open(_ p: String) { path = p; load() }

    private func up() {
        guard let t = tree, !t.crumbs.isEmpty else { return }
        open(t.crumbs.count >= 2 ? t.crumbs[t.crumbs.count - 2].path : "")
    }

    private func reveal(_ it: SpaceItem) {
        guard FileManager.default.fileExists(atPath: it.path) else {
            let v = tree?.volume ?? "диск"
            app?.showInfo("Диск не підключено", "«\(it.name)» лежить на \(v). Підключи диск, і подвійний клік покаже його в панелі.")
            return
        }
        app?.reveal(URL(fileURLWithPath: it.path))
    }

    // MARK: advice

    private func loadAdvice() {
        advice = try? Core.spaceAdvice(uuid: uuid)
        // The catalog may still remember what has just been deleted or moved away: only what is really there.
        if let a = advice {
            let here = a.items.filter { FileManager.default.fileExists(atPath: $0.path) }
            let gone = a.items.reduce(UInt64(0)) { $0 + $1.size } - here.reduce(UInt64(0)) { $0 + $1.size }
            advice = SpaceAdvice(items: here, count: a.count - (a.items.count - here.count), total: a.total - min(gone, a.total))
        }
        let items = advice?.items ?? []
        let existing = Set(items.map(\.path))
        checked = checked.intersection(existing)
        if checked.isEmpty && autoPick { checked = Set(items.filter { $0.size >= 500_000_000 }.map(\.path)) }
        if let a = advice {
            sideSub.stringValue = "\(a.count) \(Convert.plural(a.count)) відео, фото, звуку, проєктів і архівів від 50 МБ — \(T.size(a.total)). Двічі клікни, щоб побачити файл."
        }
        table.reloadData()
        updatePicked()
    }

    private func updatePicked() {
        let items = (advice?.items ?? []).filter { checked.contains($0.path) }
        let sum = items.reduce(UInt64(0)) { $0 + $1.size }
        let free = volume(for: uuid)?.free ?? 0
        pickedL.stringValue = items.isEmpty ? "Нічого не вибрано." : "Вибрано \(items.count) · \(T.size(sum)) → вільно стане ≈ \(T.size(free + sum))"
        let dest = destination
        destL.stringValue = dest.map { "Куди: \($0.path)" } ?? "Куди: обери теку на іншому диску"
        destL.textColor = dest == nil ? T.accent : T.muted
        moveBtn.title = items.isEmpty ? "Перенести" : "Перенести \(items.count) \(Convert.plural(items.count)) · \(T.size(sum))"
        moveBtn.isEnabled = !items.isEmpty
        deleteL.stringValue = items.isEmpty ? "Видалити…" : "Видалити \(items.count) \(Convert.plural(items.count)) · \(T.size(sum))…"
        deleteBtn.alphaValue = items.isEmpty ? 0.4 : 1
        deleteBtn.setAccessibilityLabel(deleteL.stringValue)
    }

    private var destination: URL? {
        let fm = FileManager.default
        if let s = UserDefaults.standard.string(forKey: "spaceDest"), s.hasPrefix("/Volumes/"), fm.fileExists(atPath: s) { return URL(fileURLWithPath: s) }
        if let r = app?.right.tab.url, r.path.hasPrefix("/Volumes/"), fm.fileExists(atPath: r.path) { return r }
        return nil
    }

    private func chooseDest() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Сюди"
        p.message = "Тека на іншому диску, куди перенести медіа з Мака"
        if let d = destination { p.directoryURL = d } else { p.directoryURL = URL(fileURLWithPath: "/Volumes") }
        p.beginSheetModal(for: window!) { [weak self] r in
            guard r == .OK, let u = p.url else { return }
            if !u.path.hasPrefix("/Volumes/") {
                self?.app?.showInfo("Це той самий диск", "Тека «\(u.lastPathComponent)» на системному диску: перенесення туди місця не звільнить. Обери теку на зовнішньому диску.")
                return
            }
            UserDefaults.standard.set(u.path, forKey: "spaceDest")
            self?.updatePicked()
        }
    }

    private func toggleAll() {
        let all = Set((advice?.items ?? []).map(\.path))
        checked = checked.count == all.count ? [] : all
        table.reloadData(); updatePicked()
    }

    @objc private func moveChecked() {
        guard let dest = destination else { chooseDest(); return }
        let fm = FileManager.default
        let urls = (advice?.items ?? []).filter { checked.contains($0.path) && fm.fileExists(atPath: $0.path) }.map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else { loadAdvice(); return }
        autoPick = false
        app?.transfer(urls, to: dest, kind: .move)
        pickedL.stringValue = "Переношу \(urls.count) \(Convert.plural(urls.count)) у «\(dest.lastPathComponent)»… Прогрес — зверху в головному вікні."
        moveBtn.isEnabled = false
    }

    // MARK: delete

    private var chosen: [SpaceItem] {
        (advice?.items ?? []).filter { checked.contains($0.path) && FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Two ways out, both named: for good (hold the button; the space is free at once) or to the Trash (can come back,
    /// but frees nothing until the Trash is emptied). «Скасувати» / Esc does nothing.
    static func deleteSheet(_ items: [SpaceItem]) -> (alert: NSAlert, hold: HoldButton) {
        let sum = items.reduce(UInt64(0)) { $0 + $1.size }
        var lines = items.prefix(8).map { "• \($0.name) — \(T.size($0.size))" }
        if items.count > 8 { lines.append("…і ще \(items.count - 8)") }
        let (a, hb) = HoldConfirm.make(
            title: "Видалити \(items.count) \(Convert.plural(items.count)) · \(T.size(sum))?",
            text: lines.joined(separator: "\n") + "\n\n«Видалити назавжди» звільняє місце одразу, повернути не можна. «У Смітник» — можна повернути, але місце звільниться лише після очищення Смітника.",
            hold: "Видалити назавжди", others: ["У Смітник"])
        a.buttons.first?.keyEquivalent = ""   // Return must not delete anything by accident
        return (a, hb)
    }

    private func askDelete() {
        let items = chosen
        guard !items.isEmpty, let w = window else { if !checked.isEmpty { loadAdvice() }; return }
        let (a, hb) = Self.deleteSheet(items)
        HoldConfirm.present(a, hb, in: w) { [weak self] r in
            if r == HoldConfirm.holdCode { self?.delete(items, forever: true) }
            else if r == .alertFirstButtonReturn { self?.delete(items, forever: false) }
        }
    }

    /// Removes for good exactly these files (never a folder): how many went, how much, and what did not.
    static func removeForever(_ items: [SpaceItem]) -> (n: Int, freed: UInt64, failed: [String]) {
        var freed: UInt64 = 0, n = 0
        var failed: [String] = []
        for it in items {
            var isDir: ObjCBool = false
            guard !it.is_dir, FileManager.default.fileExists(atPath: it.path, isDirectory: &isDir), !isDir.boolValue else {
                failed.append("\(it.name): це не файл або його вже нема"); continue
            }
            do { try FileManager.default.removeItem(atPath: it.path); n += 1; freed += it.size }
            catch { failed.append("\(it.name): \(error.localizedDescription)") }
        }
        return (n, freed, failed)
    }

    /// Deletes exactly the files named in the sheet.
    private func delete(_ items: [SpaceItem], forever: Bool) {
        autoPick = false
        if forever {
            let (n, freed, failed) = Self.removeForever(items)
            if n > 0 { app?.note("Видалено назавжди: \(n) \(Convert.plural(n)), звільнено \(T.size(freed))") }
            if !failed.isEmpty { app?.showError("Не вдалося видалити:\n" + failed.prefix(5).joined(separator: "\n")) }
        } else {
            app?.trash(items.map { URL(fileURLWithPath: $0.path) })   // ⌘Z in the main window brings them back
        }
        checked.subtract(items.map(\.path))
        loadAdvice()
        app?.sidebar.reloadVolumes()
        load()
        jobsFinished()
    }

    /// Called by the app when every copy/move job is done: refresh the catalog of the Mac, then the view.
    func jobsFinished() {
        guard window?.isVisible == true, let sys = systemUUID, let v = volume(for: sys) else { return }
        app?.indexVolumes([v], force: true)
        waitTimer?.invalidate()
        waitTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if !Core.indexStatus().contains(where: { $0.uuid == sys && $0.scanning }) {
                t.invalidate()
                if self.uuid == sys { self.loadAdvice(); self.load() }
            }
        }
    }

    @objc private func revealAdvice() {
        let r = table.clickedRow
        guard r >= 0, let it = advice?.items[r] else { return }
        reveal(it)
    }

    func numberOfRows(in t: NSTableView) -> Int { advice?.items.count ?? 0 }

    func tableView(_ t: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard let it = advice?.items[row] else { return nil }
        let v = NSView()
        let box = checkBox("", target: self, action: #selector(toggleRow(_:)))
        box.tag = row
        box.state = checked.contains(it.path) ? .on : .off
        box.translatesAutoresizingMaskIntoConstraints = false
        let dot = Fill(Kinds.color(it.kind)); dot.wantsLayer = true; dot.layer?.cornerRadius = 2
        let name = label(it.name, T.ui(13), T.fg)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folder = ((it.path as NSString).deletingLastPathComponent).replacingOccurrences(of: home, with: "~")
        let where_ = label(folder, T.ui(10.5), T.muted)
        let size = label(T.size(it.size), T.digits(11.5), it.size >= 1_000_000_000 ? T.accent : T.fg2)
        size.alignment = .right
        [box, dot, name, where_, size].forEach(v.addSubview)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        where_.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 14), box.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            dot.leadingAnchor.constraint(equalTo: box.trailingAnchor, constant: 4), dot.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7),
            name.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7), name.topAnchor.constraint(equalTo: v.topAnchor, constant: 4),
            name.trailingAnchor.constraint(lessThanOrEqualTo: size.leadingAnchor, constant: -8),
            where_.leadingAnchor.constraint(equalTo: name.leadingAnchor), where_.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            where_.trailingAnchor.constraint(lessThanOrEqualTo: size.leadingAnchor, constant: -8),
            size.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -16), size.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        return v
    }

    @objc private func toggleRow(_ b: NSButton) {
        guard let it = advice?.items[b.tag] else { return }
        if b.state == .on { checked.insert(it.path) } else { checked.remove(it.path) }
        updatePicked()
    }
}

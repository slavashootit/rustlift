// T27 «Статус зверху»: what is running (copy, move, convert, archive, Drive) shows in the empty middle of the toolbar,
// as in ForkLift: one line with a progress bar and a stop button; a click opens the queue with every job.
import AppKit

/// The status line. Whatever writes its text (jobs, notes, Drive) also tells the pill to show or hide itself.
final class StatusLabel: NSTextField {
    var onChange: (() -> Void)?
    override var stringValue: String { didSet { onChange?() } }

    convenience init() {
        self.init(labelWithString: "")
        font = T.digits(11.5)   // T29: figures of one width — «42 %» does not jitter
        textColor = T.fg2
        lineBreakMode = .byTruncatingTail
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
}

/// One running job in the queue.
struct ActivityItem {
    var title: String
    var detail: String
    var fraction: Double?
    var current: String?
    var stop: (() -> Void)?
    /// Copy / move job whose files are listed below the queue.
    var files: UInt64? = nil
    /// Keeps the row's view between updates (a button rebuilt under the pointer loses the click).
    var key = ""
    var paused = false
    var pause: (() -> Void)? = nil
    var up: (() -> Void)? = nil
    var down: (() -> Void)? = nil
}

/// The pill in the toolbar: icon, the status text, a thin progress bar while something runs, «+N» for more jobs, a stop button.
final class ActivityPill: Hit {
    let text: StatusLabel
    let bar: ProgressBar
    private let icon = symbol("arrow.triangle.2.circlepath", 13, T.muted)
    private let badge = label("", T.digits(10.5), T.muted)
    private let stop = Hit()
    private var centered: NSLayoutConstraint!
    private var topped: NSLayoutConstraint!
    var onStop: (() -> Void)?

    init(text: StatusLabel, bar: ProgressBar) {
        self.text = text
        self.bar = bar
        super.init(frame: .zero)
        wantsLayer = true
        baseColor = T.field
        hoverColor = T.hover
        radius = 8
        isHidden = true
        setAccessibilityRole(.button)
        setAccessibilityLabel("Статус завдань")
        toolTip = "Клік — черга завдань"

        let x = symbol("xmark", 10, T.muted)
        stop.hoverColor = T.hover
        stop.radius = 4
        stop.toolTip = "Зупинити (⌘.)"
        stop.setAccessibilityLabel("Зупинити завдання")
        stop.setAccessibilityRole(.button)
        stop.onClick = { [weak self] in self?.onStop?() }
        stop.addSubview(x)
        badge.lineBreakMode = .byClipping
        [icon, text, bar, badge, stop].forEach(addSubview)
        centered = text.centerYAnchor.constraint(equalTo: centerYAnchor)
        topped = text.topAnchor.constraint(equalTo: topAnchor, constant: 5)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            text.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -6),
            centered,
            bar.leadingAnchor.constraint(equalTo: text.leadingAnchor), bar.trailingAnchor.constraint(equalTo: badge.leadingAnchor, constant: -8),
            bar.topAnchor.constraint(equalTo: text.bottomAnchor, constant: 4), bar.heightAnchor.constraint(equalToConstant: 3),
            stop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), stop.centerYAnchor.constraint(equalTo: centerYAnchor),
            stop.widthAnchor.constraint(equalToConstant: 20), stop.heightAnchor.constraint(equalToConstant: 20),
            x.centerXAnchor.constraint(equalTo: stop.centerXAnchor), x.centerYAnchor.constraint(equalTo: stop.centerYAnchor),
            badge.trailingAnchor.constraint(equalTo: stop.leadingAnchor, constant: -4), badge.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A finished job shows a tick and a soft green flash (T29); it stays a tick until something runs again or the pill goes.
    private(set) var isDone = false

    /// The tick pops in (spring `pop`) and a green glow fades over the pill in 0,6 s.
    private func flashDone() {
        guard Motion.on else { return }
        subviews.filter { $0 is Motion.Wash }.forEach { $0.removeFromSuperview() }
        let glow = Motion.Wash(frame: bounds, color: T.ok, radius: radius)
        addSubview(glow, positioned: .below, relativeTo: subviews.first)
        Motion.timed(0.6, ease: { $0 }, apply: { t in glow.alphaValue = CGFloat(0.26 * (1 - t * t)) },
                     done: { glow.removeFromSuperview() })
        icon.wantsLayer = true
        guard let il = icon.layer else { return }
        let sp = Spring(0.4, .pop)
        sp.target = 1
        Motion.run { dt in
            sp.step(dt)
            let p = CGPoint(x: il.bounds.midX, y: il.bounds.midY)
            Motion.plain { il.transform = Motion.scale(il, CGFloat(sp.x), about: p) }
            if sp.atRest { Motion.plain { il.transform = CATransform3DIdentity }; return false }
            return true
        }
    }

    func apply(visible: Bool, running: Bool, showBar: Bool, more: Int, finished: Bool = false) {
        // Appears and goes on a spring (scale 0,96 + fade); the going is a short fade of a snapshot.
        if visible && isHidden { isHidden = false; Motion.reveal(self, anchor: CGPoint(x: 0.5, y: 0.5), from: 0.96) }
        else if !visible && !isHidden { Motion.ghostOut(self, anchor: CGPoint(x: 0.5, y: 0.5)); isHidden = true }
        if running || !visible { isDone = false }
        if finished && visible { isDone = true; flashDone() }
        stop.isHidden = !running
        bar.isHidden = !showBar
        badge.stringValue = more > 0 ? "+\(more)" : ""
        centered.isActive = !showBar
        topped.isActive = showBar
        icon.image = NSImage(systemSymbolName: isDone ? "checkmark" : "arrow.triangle.2.circlepath", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: isDone ? .semibold : .regular))
        icon.contentTintColor = running ? T.accent : (isDone ? T.ok : T.muted)
        setAccessibilityValue(text.stringValue)
    }
}

/// The queue: every running job with its own bar and stop, then what finished lately.
final class ActivityPanel: NSObject {
    private let popover = NSPopover()
    private let stack = NSStackView()
    private let root = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 120))
    var isShown: Bool { popover.isShown }
    /// The files being copied: stays in place between updates, so scrolling is not thrown back.
    private let list = FileList()
    private var jobRows: [String: JobRow] = [:]
    private weak var anchor: NSView?

    override init() {
        super.init()
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        let vc = NSViewController()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14), stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14), stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            root.widthAnchor.constraint(equalToConstant: 380),
        ])
        vc.view = root
        popover.contentViewController = vc
    }

    func toggle(from view: NSView, items: [ActivityItem], recent: [String]) {
        if popover.isShown { popover.close(); return }
        anchor = view
        list.reset()
        reload(items: items, recent: recent)
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    func close() { popover.close() }
    /// Selftest: what is on screen.
    var view: NSView { root }
    var listed: (rows: Int, height: CGFloat) { (list.rows, list.height) }

    func reload(items: [ActivityItem], recent: [String]) {
        guard popover.isShown || popover.contentViewController?.view.window == nil else { return }
        let keys = items.enumerated().map { $0.element.key.isEmpty ? "\($0.element.title) \($0.offset)" : $0.element.key }
        jobRows = jobRows.filter { keys.contains($0.key) }
        let kept = Set(jobRows.values.map(ObjectIdentifier.init))
        stack.arrangedSubviews.filter { $0 !== list && !kept.contains(ObjectIdentifier($0)) }
            .forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        list.show(items.compactMap(\.files))
        if items.isEmpty && recent.isEmpty {
            stack.addArrangedSubview(label("Нічого не відбувається", T.ui(11.5), T.muted))
        }
        if list.rows > 0 {
            if list.superview == nil { stack.addArrangedSubview(list) }
        } else if list.superview != nil {
            stack.removeArrangedSubview(list); list.removeFromSuperview()
        }
        for (i, it) in items.enumerated() {
            let r = jobRows[keys[i]] ?? JobRow()
            jobRows[keys[i]] = r
            r.update(it)
            if i >= stack.arrangedSubviews.count || stack.arrangedSubviews[i] !== r { stack.insertArrangedSubview(r, at: i) }
        }
        if !recent.isEmpty {
            if !items.isEmpty { stack.addArrangedSubview(Fill(T.line)); stack.arrangedSubviews.last?.heightAnchor.constraint(equalToConstant: 1).isActive = true }
            stack.addArrangedSubview(label("Нещодавно", T.ui(10.5, .medium), T.muted))
            for r in recent.prefix(list.rows > 0 ? 2 : 5) {
                let l = label(r, T.ui(11.5), T.fg2)
                l.lineBreakMode = .byTruncatingTail
                l.widthAnchor.constraint(lessThanOrEqualToConstant: 350).isActive = true
                stack.addArrangedSubview(l)
            }
        }
        // The list takes what is left down to the bottom of the window, never more.
        if list.rows > 0 {
            list.height = 0
            root.layoutSubtreeIfNeeded()
            list.height = min(list.fullHeight, max(room() - stack.fittingSize.height - 28, FileList.rowHeight * 3))
        }
        root.layoutSubtreeIfNeeded()
        let size = NSSize(width: 380, height: stack.fittingSize.height + 28)
        if popover.contentSize != size { popover.contentSize = size }
    }

    /// Points between the status line and the bottom edge of its window (less the popover's arrow and a margin).
    private func room() -> CGFloat {
        guard let a = anchor, let w = a.window else { return 400 }
        return w.convertToScreen(a.convert(a.bounds, to: nil)).minY - w.frame.minY - 26
    }
}

/// One job in the queue: title, progress and its buttons (up, down, pause, stop).
final class JobRow: NSView {
    private let title = label("", T.ui(11.5, .medium), T.fg)
    private let detail = label("", T.digits(10.5), T.muted)
    private let bar = ProgressBar()
    private let current = label("", T.ui(10.5), T.muted)
    private let up = JobButton("chevron.up", "Вище в черзі")
    private let down = JobButton("chevron.down", "Нижче в черзі")
    private let pause = JobButton("pause.fill", "Пауза")
    private let stop = JobButton("xmark", "Зупинити")

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        for l in [title, detail, current] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let col = NSStackView(views: [title, detail, bar, current])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 3
        col.translatesAutoresizingMaskIntoConstraints = false
        let buttons = NSStackView(views: [up, down, pause, stop])
        buttons.spacing = 2
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.setHuggingPriority(.required, for: .horizontal)
        addSubview(col)
        addSubview(buttons)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 352),
            col.topAnchor.constraint(equalTo: topAnchor), col.bottomAnchor.constraint(equalTo: bottomAnchor),
            col.leadingAnchor.constraint(equalTo: leadingAnchor),
            col.trailingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: -8),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor), buttons.topAnchor.constraint(equalTo: topAnchor),
            bar.widthAnchor.constraint(equalTo: col.widthAnchor), bar.heightAnchor.constraint(equalToConstant: 3),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ it: ActivityItem) {
        title.stringValue = it.title
        detail.stringValue = it.detail
        detail.textColor = it.paused ? T.accent : T.muted
        bar.fraction = it.fraction ?? 0
        bar.isHidden = it.fraction == nil
        current.stringValue = it.current ?? ""
        current.isHidden = (it.current ?? "").isEmpty
        up.onClick = it.up
        down.onClick = it.down
        // Arrows only when there is somewhere to move; a dimmed one keeps the buttons from jumping.
        let queue = it.up != nil || it.down != nil
        up.isHidden = !queue; down.isHidden = !queue
        up.alphaValue = it.up == nil ? 0.3 : 1
        down.alphaValue = it.down == nil ? 0.3 : 1
        pause.onClick = it.pause
        pause.isHidden = it.pause == nil
        pause.set(it.paused ? "play.fill" : "pause.fill", it.paused ? "Продовжити" : "Пауза")
        stop.onClick = it.stop
        stop.isHidden = it.stop == nil
    }
}

final class JobButton: Hit {
    private let image: NSImageView
    private var name = ""

    init(_ symbolName: String, _ tip: String) {
        image = symbol(symbolName, 10, T.muted)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        hoverColor = T.hover
        radius = 4
        addSubview(image)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20), heightAnchor.constraint(equalToConstant: 20),
            image.centerXAnchor.constraint(equalTo: centerXAnchor), image.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.button)
        set(symbolName, tip)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ symbolName: String, _ tip: String) {
        guard symbolName + tip != name else { return }
        name = symbolName + tip
        image.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tip)?.withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        toolTip = tip
        setAccessibilityLabel(tip)
    }
}

/// The files of every running copy / move: what goes now on top, then the waiting ones, the finished at the bottom.
final class FileList: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    static let rowHeight: CGFloat = 20
    private let table = NSTableView()
    private var files: [JobFile] = []
    private var read = Date.distantPast
    private var tall: NSLayoutConstraint!
    var rows: Int { files.count }
    var fullHeight: CGFloat { CGFloat(files.count) * Self.rowHeight }
    var height: CGFloat { get { tall.constant } set { tall.constant = newValue } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        col.width = 352
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        documentView = table
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        tall = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 352), tall])
    }
    required init?(coder: NSCoder) { fatalError() }

    func reset() { read = .distantPast; files = []; table.reloadData() }

    /// Reads the files at most twice a second: a big folder has thousands of them.
    func show(_ jobs: [UInt64]) {
        guard !jobs.isEmpty else { files = []; table.reloadData(); return }
        guard Date().timeIntervalSince(read) >= 0.5 else { return }
        read = Date()
        set(Self.order(jobs.flatMap(Core.files)))
    }

    static func order(_ all: [JobFile]) -> [JobFile] {
        all.filter { !$0.finished && $0.done > 0 } + all.filter { !$0.finished && $0.done == 0 } + all.filter(\.finished)
    }

    private func set(_ new: [JobFile]) {
        guard new != files else { return }
        files = new
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let f = files[row]
        let going = !f.finished && f.done > 0
        let cell = NSView()
        let mark = symbol(f.finished ? "checkmark" : going ? "arrow.right" : "clock", 9, f.finished ? T.ok : going ? T.accent : T.off)
        let name = label((f.name as NSString).lastPathComponent, T.ui(11), f.finished ? T.muted : going ? T.fg : T.fg2)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let right = label(going && f.size > 0 ? "\(Int(Double(f.done) / Double(f.size) * 100)) % · \(T.size(f.size))" : f.size > 0 ? T.size(f.size) : "",
                          T.digits(10.5), going ? T.accent : T.muted)
        right.setContentCompressionResistancePriority(.required, for: .horizontal)
        cell.toolTip = f.name
        [mark, name, right].forEach(cell.addSubview)
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: cell.leadingAnchor), mark.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 12),
            name.leadingAnchor.constraint(equalTo: mark.trailingAnchor, constant: 6), name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -8),
            right.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2), right.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

/// `--selftest`: the queue lists every file of a copy and stays inside the room it has.
func fileListSelftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let src = base.appendingPathComponent("Список/Зйомка"), dest = base.appendingPathComponent("Список/Куди")
    for d in [src, dest] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
    for i in 1...40 { fm.createFile(atPath: src.appendingPathComponent("кліп_\(i).mov").path, contents: Data(repeating: 0, count: i * 100)) }
    guard let id = try? Core.startJob(.copy, [src.path], to: dest.path) else { check("черга: список файлів копіювання", false, "не стартувало"); return }
    let deadline = Date().addingTimeInterval(10)
    while (try? Core.status(id))?.finished != true && Date() < deadline { usleep(20_000) }
    let panel = ActivityPanel()
    panel.reload(items: [
        ActivityItem(title: "Копіювання в «Куди»", detail: "40 з 40 файлів", fraction: 1, stop: {}, files: id, key: "1", pause: {}, down: {}),
        ActivityItem(title: "Перенесення в «KINGSTON»", detail: "Пауза · 3 з 12 файлів", fraction: 0.25, stop: {}, key: "2", paused: true, pause: {}, up: {}),
    ], recent: [])
    let l = panel.listed
    check("черга: список усіх файлів копіювання, не вищий за вільне місце, далі прокрутка",
          l.rows == 40 && l.height >= 200 && l.height < 40 * FileList.rowHeight, "рядків \(l.rows), висота \(Int(l.height))")
    if let path = ProcessInfo.processInfo.environment["RL_SNAP"] {
        let v = panel.view
        v.appearance = NSAppearance(named: .darkAqua)
        v.frame = NSRect(x: 0, y: 0, width: 380, height: v.fittingSize.height)
        v.wantsLayer = true; v.layer?.backgroundColor = NSColor(white: 0.14, alpha: 1).cgColor
        v.layoutSubtreeIfNeeded()
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}

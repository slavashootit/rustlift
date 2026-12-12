// T26 — розвантаження картки камери: a banner when a card with clips is plugged in, a window to pick the folder,
// progress, and a clear «можна форматувати» at the end. The copying and checking are in the core (offload.rs).
import AppKit
import UserNotifications

struct OffloadClip: Decodable { let rel: String; let path: String; let name: String; let size: UInt64; let mtime: Int64; let photo: Bool }
struct OffloadCard: Decodable {
    let root: String; let name: String; let card_id: String; let camera: String
    let is_card: Bool; let shallow_media: Bool; let clips: [OffloadClip]
    let videos: UInt64; let photos: UInt64; let video_bytes: UInt64; let photo_bytes: UInt64; let first: Int64; let last: Int64
}
struct OffloadItem: Decodable { let rel: String; let src: String; let name: String; let size: UInt64; let photo: Bool; let action: String; let dest: String }
struct OffloadPlan: Decodable {
    let card: OffloadCard; let dest: String; let items: [OffloadItem]
    let to_copy: UInt64; let to_check: UInt64; let copy_bytes: UInt64; let before: UInt64; let before_dirs: [String]
    let videos_here: UInt64; let photos_here: UInt64; let need: UInt64; let free: UInt64; let enough: Bool; let muted: Bool; let recent: [String]
    /// Clips still to bring over (new ones and ones to check against a same-named file).
    var todo: UInt64 { to_copy + to_check }
    var todoBytes: UInt64 { items.filter { $0.action != "before" }.reduce(0) { $0 + $1.size } }
}
struct OffloadDone: Decodable { let rel: String; let name: String; let dest: String; let photo: Bool; let status: String; let error: String?; let hash: String }
struct OffloadReport: Decodable {
    let card_id: String; let card: String; let camera: String; let root: String; let dest: String; let items: [OffloadDone]
    let copied: UInt64; let exists: UInt64; let before: UInt64; let failed: UInt64; let skipped: UInt64
    let cancelled: Bool; let safe_to_format: Bool; let bytes: UInt64; let secs: Double; let error: String?
}

extension Core {
    /// `dest` empty — only what the history knows (for the banner). History: RUSTLIFT_OFFLOAD_HISTORY or the real one.
    static func offloadPlan(_ root: String, dest: String, key: String) throws -> OffloadPlan {
        try callPublic(rl_offload_plan(root, dest, key, ""), OffloadPlan.self)
    }
    static func offloadStart(_ root: String, dest: String, key: String) throws -> UInt64 {
        try callPublic(rl_offload_start(root, dest, key, ""), UInt64.self)
    }
    static func offloadReport(_ id: UInt64) -> OffloadReport? { try? callPublic(rl_offload_report(id), OffloadReport.self) }
    static func offloadMute(_ key: String, _ on: Bool) { _ = try? callPublic(rl_offload_mute(key, "", on), Bool?.self) }
}

enum OffloadText {
    static func clips(_ n: UInt64) -> String {
        let (m10, m100) = (n % 10, n % 100)
        let w = m10 == 1 && m100 != 11 ? "кліп" : (2...4).contains(m10) && !(12...14).contains(m100) ? "кліпи" : "кліпів"
        return "\(n) \(w)"
    }
    static func newWord(_ n: UInt64) -> String {
        let (m10, m100) = (n % 10, n % 100)
        return "\(n) " + (m10 == 1 && m100 != 11 ? "новий" : "нових")
    }
    static func cardTitle(_ c: OffloadCard) -> String {
        c.camera.isEmpty ? "Картка «\(c.name)»" : "Картка \(c.camera) «\(c.name)»"
    }
    static func banner(_ p: OffloadPlan) -> String {
        let total = UInt64(p.card.clips.count)
        if p.todo == 0 { return "\(cardTitle(p.card)): усе вже розвантажено (\(total)) — можна форматувати" }
        let fresh = p.before > 0 ? ", \(newWord(p.todo))" : ""
        return "\(cardTitle(p.card)) · \(clips(total))\(fresh) · \(T.size(p.todoBytes))"
    }
    static let day: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "uk_UA"); f.dateFormat = "d MMMM yyyy"; return f }()
    static func dates(_ c: OffloadCard) -> String {
        guard c.first > 0 else { return "" }
        let a = day.string(from: Date(timeIntervalSince1970: TimeInterval(c.first)))
        let b = day.string(from: Date(timeIntervalSince1970: TimeInterval(c.last)))
        return a == b ? "знято \(a)" : "знято \(a) – \(b)"
    }
    /// «!FOOTAGE» for /…/!FOOTAGE.
    static func short(_ path: String) -> String { (path as NSString).lastPathComponent }
}

// MARK: - Controller

final class OffloadController: NSObject {
    weak var app: AppDelegate?
    /// Validators: their disk images count as cards (the user's real disks are never images).
    var allowImages = ProcessInfo.processInfo.environment["RUSTLIFT_OFFLOAD_IMAGES"] != nil
    private var offered: Set<String> = []
    private(set) var banner: OffloadBanner?
    private(set) var window: OffloadWindow?
    /// Host for the banner when there is no main window (selftest).
    var bannerHost: NSWindow?

    static let maxFlash: UInt64 = 512 * 1_000_000_000

    func volumesChanged(_ vols: [Volume]) {
        let online = vols.filter { $0.online && $0.path != "/" && $0.removable && (!$0.image || allowImages) }
        let keys = Set(online.map { EjectController.key($0) })
        offered = offered.intersection(keys)
        if let b = banner, !keys.contains(b.key), window?.running == nil { hideBanner() }
        for v in online where !offered.contains(EjectController.key(v)) {
            offered.insert(EjectController.key(v))
            check(v)
        }
    }

    /// A card is offered when it has the camera structure, or it is a small removable disk with clips near the top.
    static func offerable(_ p: OffloadPlan, _ v: Volume) -> Bool {
        !p.muted && !p.card.clips.isEmpty && (p.card.is_card || (v.total > 0 && v.total <= maxFlash && p.card.shallow_media))
    }

    private func check(_ v: Volume) {
        let key = EjectController.key(v)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let p = try? Core.offloadPlan(v.path, dest: "", key: key) else { return }
            DispatchQueue.main.async {
                guard let self, Self.offerable(p, v) else { return }
                self.showBanner(v, p)
            }
        }
    }

    func showBanner(_ v: Volume, _ p: OffloadPlan) {
        guard let host = app?.window ?? bannerHost else { return }
        hideBanner()
        let b = OffloadBanner(volume: v, plan: p, controller: self)
        banner = b
        b.attach(to: host)
    }

    func hideBanner() {
        banner?.detach()
        banner = nil
    }

    func mute(_ v: Volume) {
        Core.offloadMute(EjectController.key(v), true)
        hideBanner()
        app?.note("«\(v.name)» більше не пропонуватиму розвантажити (правий клік на касеті — «Розвантажити кліпи…»)")
    }

    /// Opens the window (from the banner or the cassette menu).
    func open(_ v: Volume, dest: String? = nil) {
        if let w = window, w.volume.path == v.path { w.showWindow(nil); w.window?.makeKeyAndOrderFront(nil); return }
        let key = EjectController.key(v)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = Result { try Core.offloadPlan(v.path, dest: "", key: key) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch r {
                case .success(let p) where !p.card.clips.isEmpty: self.openWindow(v, p, dest: dest ?? self.defaultDest(v))
                case .success: self.app?.note("На «\(v.name)» нема відео й фото")
                case .failure(let e): self.app?.say("Не вдалося прочитати «\(v.name)»: \(e.localizedDescription)", T.bad)
                }
            }
        }
    }

    @discardableResult func openWindow(_ v: Volume, _ p: OffloadPlan, dest: String) -> OffloadWindow {
        window?.close()
        let w = OffloadWindow(volume: v, plan: p, controller: self)
        window = w
        w.setDest(dest)
        w.showWindow(nil)
        w.window?.center()
        w.window?.makeKeyAndOrderFront(nil)
        return w
    }

    /// The folder of the active panel, when it is not on the card itself (the user usually stands in the project).
    private func defaultDest(_ v: Volume) -> String {
        guard let url = app?.active?.tab.url else { return "" }
        let p = url.standardizedFileURL.path
        return p == v.path || p.hasPrefix(v.path + "/") ? "" : p
    }

    func menuItems(for v: Volume) -> [NSMenuItem] {
        guard v.online, v.removable, v.path != "/" else { return [] }
        let i = NSMenuItem(title: "Розвантажити кліпи…", action: #selector(menuOpen(_:)), keyEquivalent: "")
        i.target = self
        i.representedObject = v.path
        menuVolumes[v.path] = v
        return [i]
    }
    private var menuVolumes: [String: Volume] = [:]
    @objc private func menuOpen(_ s: NSMenuItem) {
        guard let path = s.representedObject as? String, let v = menuVolumes[path] else { return }
        Core.offloadMute(EjectController.key(v), false)
        open(v)
    }

    /// Progress / result from the window go to the banner and the status bar too.
    func progress(_ text: String, _ frac: Double) {
        banner?.showProgress(text, frac)
        app?.say("Розвантаження: " + text, T.fg2)
    }

    func finished(_ v: Volume, _ r: OffloadReport) {
        let text = OffloadWindow.resultLine(r)
        banner?.showResult(r, text)
        app?.say(text, r.safe_to_format ? T.ok : T.bad)
        // Notifications need a real app bundle (the selftest binary has none).
        if !NSApp.isActive, Bundle.main.bundleIdentifier != nil {
            let c = UNMutableNotificationContent()
            c.title = r.safe_to_format ? "Картку «\(r.card)» розвантажено" : "Розвантаження «\(r.card)»: є проблеми"
            c.body = text
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "offload-\(UUID().uuidString)", content: c, trigger: nil))
        }
    }

    func eject(_ v: Volume) {
        window?.close()
        hideBanner()
        app?.ejector.eject(v)
    }

    func reveal(_ path: String) {
        guard !path.isEmpty else { return }
        if let app { app.active.go(URL(fileURLWithPath: path)); app.window.makeKeyAndOrderFront(nil) } else { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }
}

// MARK: - Buttons

private func pushButton(_ title: String, primary: Bool = false, _ target: AnyObject, _ action: Selector) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.bezelStyle = .rounded
    b.controlSize = .regular
    if primary { b.keyEquivalent = "\r" }
    b.translatesAutoresizingMaskIntoConstraints = false
    return b
}

// MARK: - Banner

/// A floating strip at the top of the main window (a child window: the panes do not move).
final class OffloadBanner: NSObject {
    let volume: Volume
    var key: String { EjectController.key(volume) }
    private(set) var plan: OffloadPlan
    private weak var controller: OffloadController?
    let panel: NSPanel
    let text = label("", T.ui(13, .medium), T.fg)
    private let icon = symbol("sdcard", 15, T.accent)
    private let bar = ProgressBar()
    private var action: NSButton!
    private let close = Hit()
    private weak var host: NSWindow?
    private var mode = "offer"

    init(volume: Volume, plan: OffloadPlan, controller: OffloadController) {
        self.volume = volume
        self.plan = plan
        self.controller = controller
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 44), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        let box = BannerView(frame: panel.contentLayoutRect)
        box.menuProvider = { [weak self] in self?.contextMenu() }
        box.autoresizingMask = [.width, .height]
        panel.contentView = box
        action = pushButton("Розвантажити…", primary: false, self, #selector(go))
        close.radius = 4; close.hoverColor = T.hover
        close.toolTip = "Сховати до наступного підключення"
        close.onClick = { [weak self] in self?.controller?.hideBanner() }
        let x = symbol("xmark", 10, T.muted)
        close.addSubview(x)
        text.lineBreakMode = .byTruncatingMiddle
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.isHidden = true
        [icon, text, bar, action, close].forEach { box.addSubview($0) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14), icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10), text.centerYAnchor.constraint(equalTo: box.centerYAnchor, constant: bar.isHidden ? 0 : -4),
            text.trailingAnchor.constraint(lessThanOrEqualTo: action.leadingAnchor, constant: -12),
            bar.leadingAnchor.constraint(equalTo: text.leadingAnchor), bar.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -7), bar.heightAnchor.constraint(equalToConstant: 3),
            action.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -8), action.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10), close.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 22), close.heightAnchor.constraint(equalToConstant: 22),
            x.centerXAnchor.constraint(equalTo: close.centerXAnchor), x.centerYAnchor.constraint(equalTo: close.centerYAnchor),
        ])
        showOffer(plan)
    }

    func showOffer(_ p: OffloadPlan) {
        mode = p.todo == 0 ? "done" : "offer"
        text.stringValue = OffloadText.banner(p)
        text.textColor = p.todo == 0 ? T.ok : T.fg
        action.title = p.todo == 0 ? "Показати" : "Розвантажити…"
        bar.isHidden = true
        text.setAccessibilityLabel(text.stringValue)
    }

    func showProgress(_ s: String, _ frac: Double) {
        mode = "run"
        text.stringValue = "«\(volume.name)»: \(s)"
        text.textColor = T.fg
        bar.isHidden = false
        bar.fraction = frac
        action.title = "Відкрити"
    }

    func showResult(_ r: OffloadReport, _ line: String) {
        mode = r.safe_to_format ? "ejectable" : "problem"
        text.stringValue = line
        text.textColor = r.safe_to_format ? T.ok : T.bad
        bar.isHidden = true
        action.title = r.safe_to_format ? "Вийняти картку" : "Відкрити"
    }

    @objc private func go() {
        guard let c = controller else { return }
        switch mode {
        case "ejectable": c.eject(volume)
        case "done": c.open(volume)
        default: c.open(volume)
        }
    }

    private func contextMenu() -> NSMenu {
        let m = NSMenu()
        let i = NSMenuItem(title: "Не пропонувати для цього диска", action: #selector(muteIt), keyEquivalent: "")
        i.target = self
        m.addItem(i)
        return m
    }
    @objc private func muteIt() { controller?.mute(volume) }

    func attach(to host: NSWindow) {
        self.host = host
        place()
        host.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        NotificationCenter.default.addObserver(self, selector: #selector(place), name: NSWindow.didResizeNotification, object: host)
    }

    @objc func place() {
        guard let host else { return }
        let w = min(680, host.frame.width - 80)
        let f = host.frame
        // Below the toolbar, centred.
        panel.setFrame(NSRect(x: f.midX - w / 2, y: f.maxY - 52 - 44 - 12, width: w, height: 44), display: true)
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        host?.removeChildWindow(panel)
        panel.orderOut(nil)
    }
}

private final class BannerView: NSView {
    var menuProvider: (() -> NSMenu?)?
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override func updateLayer() {}
    override var wantsUpdateLayer: Bool { false }
    override func draw(_ r: NSRect) {
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        T.panel.setFill(); p.fill()
        T.border.setStroke(); p.lineWidth = 1; p.stroke()
        T.accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0.5, y: 8, width: 3, height: bounds.height - 16), xRadius: 1.5, yRadius: 1.5).fill()
    }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Розвантаження картки" }
}

// MARK: - Window

final class OffloadWindow: NSWindowController, NSWindowDelegate {
    let volume: Volume
    private(set) var plan: OffloadPlan
    private weak var controller: OffloadController?
    private(set) var dest = ""
    private(set) var running: UInt64?
    private(set) var report: OffloadReport?
    private var timer: Timer?
    private var started = Date()
    private var samples: [(Date, UInt64)] = []

    let titleLabel = label("", T.ui(17, .semibold), T.fg)
    let subtitle = label("", T.ui(11.5), T.muted)
    let stats = label("", T.ui(13), T.fg2)
    let destLabel = label("", T.digits(11.5), T.fg)
    let layout = label("", T.ui(13), T.fg2)
    let space = label("", T.ui(11.5), T.muted)
    let status = label("", T.ui(13, .medium), T.fg)
    let detail = label("", T.ui(11.5), T.muted)
    private let bar = ProgressBar()
    private var chooseBtn: NSButton!
    private var recentBtn = NSPopUpButton(frame: .zero, pullsDown: true)
    private var secondary: NSButton!
    private var primary: NSButton!
    private var third: NSButton!

    init(volume: Volume, plan: OffloadPlan, controller: OffloadController) {
        self.volume = volume
        self.plan = plan
        self.controller = controller
        let w = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 420), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "Розвантажити картку"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        build()
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let root = Fill(T.bg)
        window?.contentView = root
        chooseBtn = pushButton("Обрати теку…", self, #selector(choose))
        secondary = pushButton("Скасувати", self, #selector(secondaryAction))
        secondary.keyEquivalent = "\u{1b}"
        primary = pushButton("Розвантажити", primary: true, self, #selector(primaryAction))
        third = pushButton("Показати теку", self, #selector(thirdAction))
        third.isHidden = true
        recentBtn.translatesAutoresizingMaskIntoConstraints = false
        recentBtn.bezelStyle = .rounded
        recentBtn.target = self
        recentBtn.action = #selector(pickRecent)
        let whereTitle = label("Куди", T.ui(11.5, .semibold), T.muted)
        let destBox = Fill(T.field)
        destBox.wantsLayer = true
        destBox.layer?.cornerRadius = 6
        destLabel.lineBreakMode = .byTruncatingHead
        destLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        destBox.addSubview(destLabel)
        for l in [stats, layout, detail] { l.maximumNumberOfLines = 0; l.lineBreakMode = .byWordWrapping; l.preferredMaxLayoutWidth = 612 }
        status.maximumNumberOfLines = 2; status.lineBreakMode = .byWordWrapping; status.preferredMaxLayoutWidth = 612
        bar.isHidden = true
        let views: [NSView] = [titleLabel, subtitle, stats, whereTitle, destBox, chooseBtn, recentBtn, layout, space, bar, status, detail, third, secondary, primary]
        views.forEach { root.addSubview($0) }
        let m: CGFloat = 24
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 38), titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            subtitle.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4), subtitle.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            stats.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 14), stats.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            stats.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -m),
            whereTitle.topAnchor.constraint(equalTo: stats.bottomAnchor, constant: 20), whereTitle.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            destBox.topAnchor.constraint(equalTo: whereTitle.bottomAnchor, constant: 6), destBox.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            destBox.heightAnchor.constraint(equalToConstant: 30),
            destBox.trailingAnchor.constraint(equalTo: chooseBtn.leadingAnchor, constant: -8),
            destLabel.leadingAnchor.constraint(equalTo: destBox.leadingAnchor, constant: 10), destLabel.trailingAnchor.constraint(equalTo: destBox.trailingAnchor, constant: -10),
            destLabel.centerYAnchor.constraint(equalTo: destBox.centerYAnchor),
            chooseBtn.centerYAnchor.constraint(equalTo: destBox.centerYAnchor), chooseBtn.trailingAnchor.constraint(equalTo: recentBtn.leadingAnchor, constant: -4),
            recentBtn.centerYAnchor.constraint(equalTo: destBox.centerYAnchor), recentBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            recentBtn.widthAnchor.constraint(equalToConstant: 92),
            layout.topAnchor.constraint(equalTo: destBox.bottomAnchor, constant: 12), layout.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            layout.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -m),
            space.topAnchor.constraint(equalTo: layout.bottomAnchor, constant: 4), space.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            bar.topAnchor.constraint(equalTo: space.bottomAnchor, constant: 18), bar.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m), bar.heightAnchor.constraint(equalToConstant: 5),
            status.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10), status.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -m),
            detail.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6), detail.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -m),
            primary.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m), primary.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            secondary.trailingAnchor.constraint(equalTo: primary.leadingAnchor, constant: -8), secondary.centerYAnchor.constraint(equalTo: primary.centerYAnchor),
            third.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m), third.centerYAnchor.constraint(equalTo: primary.centerYAnchor),
        ])
    }

    // MARK: state

    func setDest(_ d: String) {
        dest = d
        replan()
    }

    private func replan() {
        guard running == nil else { return }
        if let p = try? Core.offloadPlan(volume.path, dest: dest, key: EjectController.key(volume)) {
            plan = p
            refresh()
        } else if !dest.isEmpty {
            refresh(error: "Тека на самій картці — обери теку на іншому диску")
        }
    }

    func refresh(error: String? = nil) {
        let c = plan.card
        titleLabel.stringValue = OffloadText.cardTitle(c)
        subtitle.stringValue = [OffloadText.clips(UInt64(c.clips.count)), T.size(c.video_bytes + c.photo_bytes), OffloadText.dates(c)].filter { !$0.isEmpty }.joined(separator: " · ")
        var s: [String] = []
        if c.videos > 0 { s.append("Відео: \(c.videos) (\(T.size(c.video_bytes)))") }
        if c.photos > 0 { s.append("Фото: \(c.photos) (\(T.size(c.photo_bytes))) — у підтеку «фото»") }
        if plan.before > 0 {
            let dirs = plan.before_dirs.map { OffloadText.short($0) }.joined(separator: ", ")
            s.append("Уже розвантажено раніше: \(OffloadText.clips(plan.before))" + (dirs.isEmpty ? "" : " → \(dirs)") + " — їх не копіюю")
        }
        stats.stringValue = s.joined(separator: "\n")
        destLabel.stringValue = dest.isEmpty ? "Обери теку, куди класти футаж" : dest
        destLabel.textColor = dest.isEmpty ? T.muted : T.fg
        rebuildRecent()
        guard report == nil else { return }
        if let error { layout.stringValue = error; layout.textColor = T.bad; space.stringValue = ""; primary.isEnabled = false; return }
        layout.textColor = T.fg2
        if dest.isEmpty {
            layout.stringValue = "Відео ляжуть пласко в обрану теку, фото — у її підтеку «фото»."
            space.stringValue = ""
        } else {
            let name = OffloadText.short(dest)
            var parts: [String] = []
            if plan.videos_here > 0 { parts.append("→ \(name)/  \(plan.videos_here) відео") }
            if plan.photos_here > 0 { parts.append("\(name)/фото/  \(plan.photos_here) фото") }
            var t = parts.isEmpty ? "Нового нема: усе вже розвантажено." : parts.joined(separator: " · ")
            if plan.to_check > 0 { t += "\nУ теці вже є \(OffloadText.clips(plan.to_check)) з такою назвою й розміром — звірю хешем, однакові пропущу." }
            layout.stringValue = t
            space.stringValue = plan.todo == 0 ? "" : "Потрібно \(T.size(plan.need)), вільно \(T.size(plan.free))" + (plan.enough ? "" : " — не вистачає місця")
            space.textColor = plan.enough ? T.muted : T.bad
        }
        if running == nil {
            primary.title = plan.todo == 0 ? "Готово" : "Розвантажити \(OffloadText.clips(plan.todo)) (\(T.size(plan.todoBytes)))"
            primary.isEnabled = plan.todo == 0 ? true : (!dest.isEmpty && plan.enough)
            chooseBtn.isEnabled = true
            secondary.title = "Скасувати"
            if plan.todo == 0 && plan.before > 0 {
                status.stringValue = "✓ Усі \(OffloadText.clips(plan.before)) вже розвантажені й звірені. Картку можна форматувати в камері."
                status.textColor = T.ok
                third.title = "Вийняти картку"; third.isHidden = false
            } else { status.stringValue = ""; third.isHidden = true }
        }
    }

    private func rebuildRecent() {
        recentBtn.removeAllItems()
        recentBtn.addItem(withTitle: "Останні")
        for r in plan.recent.prefix(5) {
            let i = NSMenuItem(title: OffloadText.short(r), action: nil, keyEquivalent: "")
            i.representedObject = r
            i.toolTip = r
            recentBtn.menu?.addItem(i)
        }
        recentBtn.isEnabled = !plan.recent.isEmpty && running == nil
    }

    @objc private func pickRecent() {
        guard let r = recentBtn.selectedItem?.representedObject as? String else { return }
        setDest(r)
    }

    @objc private func choose() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.prompt = "Сюди"
        p.message = "Куди класти футаж з «\(volume.name)»"
        if !dest.isEmpty { p.directoryURL = URL(fileURLWithPath: dest) } else if let r = plan.recent.first { p.directoryURL = URL(fileURLWithPath: r) }
        guard let w = window else { return }
        p.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .OK, let u = p.url else { return }
            self?.setDest(u.path)
        }
    }

    @objc private func primaryAction() {
        if report != nil || plan.todo == 0 { close(); return }
        start()
    }

    @objc private func secondaryAction() {
        if let id = running { Core.cancel(id); secondary.isEnabled = false; status.stringValue = "Зупиняю… (уже звірені файли лишаються)"; return }
        close()
    }

    @objc private func thirdAction() {
        if report?.safe_to_format == true || (report == nil && plan.todo == 0) { controller?.eject(volume) } else { controller?.reveal(dest) }
    }

    func start() {
        guard running == nil, !dest.isEmpty else { return }
        do {
            let id = try Core.offloadStart(volume.path, dest: dest, key: EjectController.key(volume))
            running = id
            started = Date()
            samples = []
            bar.isHidden = false
            bar.fraction = 0
            primary.isEnabled = false
            chooseBtn.isEnabled = false
            recentBtn.isEnabled = false
            secondary.title = "Зупинити"
            secondary.isEnabled = true
            third.isHidden = true
            status.textColor = T.fg
            status.stringValue = "Готуюсь…"
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.poll() }
        } catch {
            status.stringValue = error.localizedDescription
            status.textColor = T.bad
        }
    }

    func poll() {
        guard let id = running, let s = try? Core.status(id) else { return }
        if s.finished {
            guard let r = Core.offloadReport(id) else { return }
            DockProgress.card = nil
            finish(r)
            return
        }
        let frac = s.total_bytes > 0 ? Double(s.done_bytes) / Double(s.total_bytes) : 0
        bar.fraction = frac
        DockProgress.card = frac
        // Bytes are counted twice (read from the card, re-read for the check): halves are what people expect.
        let done = s.done_bytes / 2, total = s.total_bytes / 2
        samples.append((Date(), done))
        samples = samples.filter { Date().timeIntervalSince($0.0) < 6 }
        var speed = ""
        var eta = ""
        if let f = samples.first, let l = samples.last, l.0.timeIntervalSince(f.0) > 1 {
            let bps = Double(l.1 - min(f.1, l.1)) / l.0.timeIntervalSince(f.0)
            if bps > 0 {
                speed = " · \(T.size(UInt64(bps)))/с"
                let left = Double(total - min(done, total)) / bps
                eta = left < 60 ? " · <1 хв" : " · ~\(Int(left / 60 + 0.5)) хв"
            }
        }
        var now = ""
        if let c = s.current?.first {
            now = " · " + (c.frac < 0.5 ? "копіюю " : "звіряю ") + (c.path as NSString).lastPathComponent
        }
        let text = "\(s.done_files) з \(s.total_files) · \(T.size(done)) з \(T.size(total))\(speed)\(eta)\(now)"
        status.stringValue = text
        controller?.progress(text, frac)
    }

    static func resultLine(_ r: OffloadReport) -> String {
        if let e = r.error, r.items.isEmpty { return "НЕ форматуй картку: \(e)" }
        let total = UInt64(r.items.count)
        if r.safe_to_format {
            return "✓ Усі \(OffloadText.clips(total)) на місці й звірені (xxHash64). Картку можна форматувати в камері."
        }
        if r.cancelled {
            return "Зупинено: звірено \(r.copied + r.exists + r.before) з \(total). НЕ форматуй картку — не все скопійовано."
        }
        return "НЕ форматуй картку: \(OffloadText.clips(r.failed)) не скопіювались."
    }

    func finish(_ r: OffloadReport) {
        timer?.invalidate(); timer = nil
        running = nil
        report = r
        bar.fraction = r.safe_to_format ? 1 : bar.fraction
        status.stringValue = Self.resultLine(r)
        status.textColor = r.safe_to_format ? T.ok : T.bad
        var d: [String] = []
        if r.copied > 0 { d.append("Скопійовано: \(OffloadText.clips(r.copied)), \(T.size(r.bytes)) за \(Int(r.secs.rounded())) с") }
        if r.exists > 0 { d.append("Уже були в теці (хеш збігся): \(r.exists)") }
        if r.before > 0 { d.append("Розвантажено раніше: \(r.before)") }
        let bad = r.items.filter { $0.status == "failed" }
        for b in bad.prefix(8) { d.append("✗ \(b.name): \(b.error ?? "помилка")") }
        if bad.count > 8 { d.append("… і ще \(bad.count - 8)") }
        detail.stringValue = d.joined(separator: "\n")
        detail.textColor = bad.isEmpty ? T.muted : T.bad
        primary.title = "Готово"
        primary.isEnabled = true
        secondary.isHidden = true
        third.isHidden = false
        third.title = r.safe_to_format ? "Вийняти картку" : "Показати теку"
        if !r.safe_to_format, !bad.isEmpty {
            secondary.isHidden = false
            secondary.title = "Повторити ці"
            secondary.isEnabled = true
            secondary.action = #selector(retry)
        }
        controller?.finished(volume, r)
    }

    @objc private func retry() {
        secondary.action = #selector(secondaryAction)
        report = nil
        detail.stringValue = ""
        replan()
        start()
    }

    // Closing the window mid-run does not stop the offload: the timer keeps polling, the banner and the status bar show it.
}

// MARK: - Selftest (validator, no clicks)

func offloadSelftest(card: String, dest: String, snaps: String) -> Int32 {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    NSApp.appearance = NSAppearance(named: .darkAqua)
    var fails = 0
    func check(_ ok: Bool, _ name: String, _ info: String = "") {
        print(ok ? "OK   \(name)" : "FAIL \(name) \(info)")
        if !ok { fails += 1 }
    }
    func png(_ v: NSView, _ name: String) {
        v.layoutSubtreeIfNeeded(); v.displayIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: snaps).appendingPathComponent(name + ".png"))
    }
    func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    let name = (card as NSString).lastPathComponent
    let v = Volume(uuid: "", name: name, path: card, total: 64 << 20, free: 0, fs: "ExFAT", removable: true, online: true, last_seen: 0, image: true)
    let key = EjectController.key(v)
    let ctl = OffloadController()
    ctl.allowImages = true
    let host = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    ctl.bannerHost = host

    guard let p = try? Core.offloadPlan(card, dest: "", key: key) else { print("FAIL план картки не прочитано"); return 1 }
    check(p.card.camera == "Sony" && p.card.is_card, "впізнано: Sony", "(\(p.card.camera))")
    check(OffloadController.offerable(p, v), "картку пропонуємо")
    ctl.showBanner(v, p)
    let bt = ctl.banner?.text.stringValue ?? ""
    check(bt.contains("Sony") && bt.contains("кліп"), "банер", "«\(bt)»")
    if let b = ctl.banner?.panel.contentView { png(b, "banner") }

    let w = ctl.openWindow(v, p, dest: dest)
    w.window?.contentView?.layoutSubtreeIfNeeded()
    let lay = w.layout.stringValue
    check(lay.contains("відео") && lay.contains("/фото/") && w.plan.todo > 0, "план у вікні", "«\(lay)»")
    if let c = w.window?.contentView { png(c, "window-plan") }

    let gate = (snaps as NSString).appendingPathComponent(".offload-gate")
    FileManager.default.createFile(atPath: gate, contents: nil)
    setenv("RUSTLIFT_OFFLOAD_GATE", gate, 1)
    w.start()
    var busy = false, raw = ""
    if w.running != nil, let r = rl_eject_check(card, key, false) {
        raw = String(cString: r); rl_free(r)
        busy = raw.contains("розвантаження")
    }
    check(busy, "картка зайнята під час копіювання", raw)
    spin(0.3); w.poll()
    if let c = w.window?.contentView { png(c, "window-run") }
    try? FileManager.default.removeItem(atPath: gate)
    let t0 = Date()
    while w.report == nil && Date().timeIntervalSince(t0) < 60 { spin(0.1); w.poll() }
    guard let r = w.report else { print("FAIL розвантаження не закінчилось за 60 с"); return 1 }
    check(r.copied == UInt64(p.card.clips.count) && r.failed == 0, "розвантажено", "(\(r.copied) з \(p.card.clips.count), помилок \(r.failed))")
    check(r.safe_to_format && w.status.stringValue.contains("можна форматувати") && (ctl.banner?.text.stringValue.contains("можна форматувати") ?? false),
          "можна форматувати", "«\(w.status.stringValue)»")
    if let c = w.window?.contentView { png(c, "window-done") }
    if let b = ctl.banner?.panel.contentView { png(b, "banner-done") }

    let again = try? Core.offloadPlan(card, dest: "", key: key)
    let again2 = again.map { OffloadText.banner($0) } ?? ""
    check(again?.todo == 0 && again2.contains("усе вже розвантажено"), "повторно: усе вже розвантажено", "«\(again2)»")
    w.close()
    ctl.hideBanner()
    print(fails == 0 ? "offload selftest: усе гаразд" : "offload selftest: помилок \(fails)")
    return fails == 0 ? 0 : 1
}

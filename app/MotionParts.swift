// T29: деталі руху — «гумова» смужка з двома краями на двох пружинах (виділення в списку, підкладка вкладки, маркер
// перетягування), кнопка-утримання для небезпечних дій, скелетні рядки.
import AppKit

/// Смужка, краї якої — дві окремі пружини: ребро в бік руху жорстке, заднє м'яке; смужка тягнеться за ціллю й наздоганяє
/// (`dbm-tab-pill`, `dbm-rubber-dock`). Вертикальна — для виділення рядка, горизонтальна — для вкладок.
final class StretchBar: NSView, Stepping {
    let vertical: Bool
    private let a = Spring(0, .lead)
    private let b = Spring(0, .lead)
    /// Початок і довжина на іншій осі (для вертикальної — x і ширина, для горизонтальної — y і висота).
    var cross: (origin: CGFloat, length: CGFloat) = (0, 0) { didSet { apply() } }
    var leadSpec = SpringSpec.lead
    var trailSpec = SpringSpec.trail
    var color: NSColor { didSet { layer?.backgroundColor = color.cgColor } }
    private(set) var placed = false
    /// Що ще має триматися країв смужки (бурштинова риска вкладки): кличеться на кожному кроці.
    var onApply: ((NSSize) -> Void)?
    override var isFlipped: Bool { vertical }

    init(vertical: Bool, color: NSColor, radius: CGFloat = 0) {
        self.vertical = vertical
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
    override func isAccessibilityElement() -> Bool { false }

    /// Куди дивиться смужка зараз (край, до якого вона йде).
    var targets: (CGFloat, CGFloat) { (CGFloat(a.target), CGFloat(b.target)) }
    var current: (CGFloat, CGFloat) { (CGFloat(a.x), CGFloat(b.x)) }
    var isMoving: Bool { !(a.atRest && b.atRest) }

    /// Новий відрізок. Перший раз, без анімації й при «зменшити рух» — стрибок.
    func move(_ lo: CGFloat, _ hi: CGFloat, animated: Bool) {
        isHidden = false
        if !placed || !animated || !Motion.on {
            placed = true
            a.jump(Double(lo)); b.jump(Double(hi))
            apply()
            return
        }
        let forward = (lo + hi) > CGFloat(a.target + b.target)
        // Край у бік руху — жорсткий, інший — м'який.
        if forward { b.spec = leadSpec; a.spec = trailSpec } else { a.spec = leadSpec; b.spec = trailSpec }
        a.target = Double(lo); b.target = Double(hi)
        MotionClock.shared.start(self)
    }

    func hide() {
        MotionClock.shared.stop(self)
        placed = false
        isHidden = true
    }

    func step(_ dt: Double) -> Bool {
        a.step(dt); b.step(dt)
        if a.atRest && b.atRest { a.jump(a.target); b.jump(b.target); apply(); return false }
        apply()
        return true
    }

    private func apply() {
        let lo = min(a.x, b.x), hi = max(a.x, b.x)
        let len = max(0, hi - lo)
        frame = vertical
            ? NSRect(x: cross.origin, y: lo, width: cross.length, height: len)
            : NSRect(x: lo, y: cross.origin, width: len, height: cross.length)
        onApply?(frame.size)
    }
}

/// Кнопка-підтвердження утриманням (`dbm-hold-button`): тримаєш — зліва заповнюється, дотримав — підтвердження;
/// відпустив раніше — заповнення пружно відкочується й кнопка «хитає головою». Space/Return теж утримуються.
/// VoiceOver «натиснути» підтверджує одразу: утримувати нічим.
final class HoldButton: NSView, Stepping {
    var onConfirm: (() -> Void)?
    let title: String
    var holdSeconds = 0.9
    private let progress = Spring(0, .release, eps: 0.002)
    private let squash = Spring(1, .snap, eps: 0.002)
    private let shake = Spring(0, SpringSpec(k: 900, c: 14), eps: 0.05)
    private(set) var holding = false
    private(set) var confirmed = false
    private var doneSince = 0.0

    var fraction: Double { progress.x }

    init(title: String) {
        self.title = title
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 34))
        toolTip = "Утримуй, щоб підтвердити"
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(title). Утримуй, щоб підтвердити")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 260, height: 34) }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { begin() }
    override func mouseUp(with e: NSEvent) { end() }
    override func keyDown(with e: NSEvent) {
        if [49, 36, 76].contains(e.keyCode) { if !e.isARepeat { begin() } } else { super.keyDown(with: e) }
    }
    override func keyUp(with e: NSEvent) { if [49, 36, 76].contains(e.keyCode) { end() } else { super.keyUp(with: e) } }
    override func accessibilityPerformPress() -> Bool { complete(); return true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill() }

    func begin() {
        guard !confirmed, !holding else { return }
        holding = true
        squash.target = 0.97
        MotionClock.shared.start(self)
    }

    func end() {
        guard holding else { return }
        holding = false
        squash.target = 1
        if progress.x < 1, !confirmed {
            if Motion.on {
                progress.target = 0
                shake.v += 260 * min(1, progress.x * 2 + 0.3)
            } else {
                progress.jump(0)
            }
        }
        MotionClock.shared.start(self)
        needsDisplay = true
    }

    private func complete() {
        guard !confirmed else { return }
        confirmed = true
        holding = false
        progress.jump(1)
        squash.jump(1); squash.v = 2.5
        MotionClock.shared.start(self)
        needsDisplay = true
        onConfirm?()
    }

    func step(_ dt: Double) -> Bool {
        if holding {
            // Поки тримаєш — заповнення рівне, як смуга прогресу; пружина вмикається на відпусканні.
            progress.x = min(1, progress.x + dt / holdSeconds); progress.v = 0; progress.target = progress.x
            if progress.x >= 1 { complete() }
        } else if !confirmed {
            progress.step(dt)
        }
        squash.step(dt); shake.step(dt)
        needsDisplay = true
        return holding || (!confirmed && !progress.atRest) || !squash.atRest || !shake.atRest
    }

    override func draw(_ r: NSRect) {
        let w = bounds.width, h = bounds.height
        var rect = bounds.insetBy(dx: 1, dy: 1)
        let s = CGFloat(squash.x)
        let ctx = NSGraphicsContext.current
        ctx?.saveGraphicsState()
        let tf = NSAffineTransform()
        tf.translateX(by: w / 2 + CGFloat(shake.x), yBy: h / 2)
        tf.scaleX(by: s, yBy: s)
        tf.translateX(by: -w / 2, yBy: -h / 2)
        tf.concat()
        rect = bounds.insetBy(dx: 1, dy: 1)
        let pill = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        (confirmed ? T.ok.withAlphaComponent(0.2) : T.field).setFill(); pill.fill()
        let tint = confirmed ? T.ok : T.bad
        tint.withAlphaComponent(0.7).setStroke(); pill.lineWidth = 1; pill.stroke()
        let text = confirmed ? "Готово" : title
        let para = NSMutableParagraphStyle(); para.alignment = .center
        func attrs(_ c: NSColor) -> [NSAttributedString.Key: Any] {
            [.font: T.ui(13, .medium), .foregroundColor: c, .paragraphStyle: para]
        }
        let th = (text as NSString).size(withAttributes: attrs(tint)).height
        let tr = NSRect(x: rect.minX + 8, y: rect.midY - th / 2, width: rect.width - 16, height: th)
        (text as NSString).draw(in: tr, withAttributes: attrs(tint))
        let f = CGFloat(max(0, min(1, progress.x)))
        if f > 0, !confirmed {
            // Заповнення зліва; напис під ним інвертується точно по межі.
            ctx?.saveGraphicsState()
            pill.addClip()
            let fill = NSRect(x: rect.minX, y: rect.minY, width: rect.width * f, height: rect.height)
            tint.setFill(); fill.fill()
            fill.clip()
            (text as NSString).draw(in: tr, withAttributes: attrs(T.onAccent))
            ctx?.restoreGraphicsState()
        }
        ctx?.restoreGraphicsState()
    }
}

/// Питання з утриманням: `NSAlert` з кнопкою-утриманням замість червоної кнопки; «Скасувати» (Esc) лишається запасним
/// шляхом для клавіатури й VoiceOver.
enum HoldConfirm {
    /// Підстановка для selftest: відповідає замість вікна (заголовок → підтверджено?).
    static var decide: ((String) -> Bool)?
    static var asked: [String] = []
    /// Код відповіді, коли небезпечну дію підтверджено утриманням.
    static let holdCode = NSApplication.ModalResponse(rawValue: 5000)

    /// Вікно питання: кнопки `others` і `cancel` (остання — Esc), а над ними кнопка-утримання `hold`.
    static func make(title: String, text: String, hold: String, cancel: String = "Скасувати", others: [String] = [],
                     style: NSAlert.Style = .warning) -> (alert: NSAlert, hold: HoldButton) {
        let a = NSAlert()
        a.alertStyle = style
        a.messageText = title
        a.informativeText = text + "\n\nЩоб підтвердити, утримуй кнопку."
        for o in others { a.addButton(withTitle: o) }
        a.addButton(withTitle: cancel)
        a.buttons.last?.keyEquivalent = "\u{1b}"
        let hb = HoldButton(title: hold)
        a.accessoryView = hb
        a.window.initialFirstResponder = hb
        return (a, hb)
    }

    /// Показує питання листом (є вікно) або модально. Підтверджене утриманням закриває його з `holdCode` після короткого
    /// «Готово»; інші кнопки — звичайні коди `alertFirstButtonReturn + i`.
    static func present(_ a: NSAlert, _ hb: HoldButton, in window: NSWindow?, done: @escaping (NSApplication.ModalResponse) -> Void) {
        hb.onConfirm = {
            let t = Timer(timeInterval: Motion.on ? 0.28 : 0.05, repeats: false) { _ in
                if let window, window.attachedSheet === a.window { window.endSheet(a.window, returnCode: holdCode) }
                else { NSApp.stopModal(withCode: holdCode); a.window.orderOut(nil) }
            }
            RunLoop.main.add(t, forMode: .common)
        }
        if let window { a.beginSheetModal(for: window, completionHandler: done) } else { done(a.runModal()) }
    }

    /// Синхронне питання (Смітник, «видалити назавжди», «забути диск»): `true` — утримано до кінця.
    static func ask(title: String, text: String, hold: String) -> Bool {
        asked.append(title)
        if let decide { return decide(title) }
        let (a, hb) = make(title: title, text: text, hold: hold)
        var yes = false
        present(a, hb, in: nil) { yes = $0 == holdCode }
        return yes
    }
}

/// Скелетні рядки: сірі смужки на місці списку, лише коли тека вантажиться довго (> 150 мс).
final class SkeletonView: NSView {
    private var phase = 0.0
    private var running: Stepping?
    override var isFlipped: Bool { true }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func viewDidMoveToSuperview() { if superview == nil { stop() } }

    func start() {
        guard Motion.on, running == nil else { needsDisplay = true; return }
        running = Motion.run { [weak self] dt in
            guard let self, !self.isHidden, self.superview != nil else { return false }
            self.phase += dt
            self.needsDisplay = true
            return true
        }
    }

    func stop() {
        if let running { MotionClock.shared.stop(running) }
        running = nil
    }

    override func draw(_ r: NSRect) {
        T.bg.setFill(); bounds.fill()
        let rowH = T.row(28)
        let n = Int(bounds.height / rowH) + 1
        let pulse = Motion.on ? 0.5 + 0.5 * sin(phase * 2 * .pi / 1.1) : 0.5
        let c = T.track.withAlphaComponent(CGFloat(0.35 + 0.30 * pulse))
        let widths: [CGFloat] = [0.46, 0.62, 0.38, 0.55, 0.7, 0.42, 0.58, 0.34]
        for i in 0..<n {
            let y = CGFloat(i) * rowH
            c.setFill()
            NSBezierPath(roundedRect: NSRect(x: 8, y: y + rowH / 2 - 8, width: 16, height: 16), xRadius: 4, yRadius: 4).fill()
            let w = max(60, (bounds.width * 0.42) * widths[i % widths.count])
            NSBezierPath(roundedRect: NSRect(x: 34, y: y + rowH / 2 - 4, width: w, height: 8), xRadius: 4, yRadius: 4).fill()
            let right = bounds.width - 16
            NSBezierPath(roundedRect: NSRect(x: right - 56, y: y + rowH / 2 - 3, width: 56, height: 6), xRadius: 3, yRadius: 3).fill()
            NSBezierPath(roundedRect: NSRect(x: right - 170, y: y + rowH / 2 - 3, width: 90, height: 6), xRadius: 3, yRadius: 3).fill()
            T.lineSoft.setFill(); NSRect(x: 0, y: y + rowH - 1, width: bounds.width, height: 1).fill()
        }
    }
}

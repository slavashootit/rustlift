// T29 «Рух»: пружини з числами, один годинник на всі рухи. «Монтажна» не міняється — додається лише рух.
// Числа — з довідника design-refs (web-motion.md §4a, DesignBookmark Motion), жорсткіші, щоб вкластися у 120–220 мс.
// Усе поважає «Зменшити рух» (T.reduceMotion): тоді нічого не рухається, значення ставляться одразу кінцеві.
import AppKit
import QuartzCore

/// Пружина з масою 1: жорсткість `k`, згасання `c` (ζ = c / 2√k).
struct SpringSpec {
    let k: Double
    let c: Double

    // Ребра майже без перельоту: на довгому стрибку (10+ рядків) навіть 7 % перельоту — це пів рядка хитання.
    static let lead = SpringSpec(k: 1600, c: 72)       // переднє ребро: жорстке
    static let trail = SpringSpec(k: 650, c: 44)       // заднє ребро: м'яке, наздоганяє — «гума»
    static let soft = SpringSpec(k: 1100, c: 50)       // панелі, зсув вмісту, поява
    static let settle = SpringSpec(k: 1400, c: 36)     // «сідання» з перельотом
    static let pop = SpringSpec(k: 1400, c: 36)        // галочка, дрібні вистрибування
    static let snap = SpringSpec(k: 2000, c: 70)       // hover / pressed кнопок
    static let dragLead = SpringSpec(k: 2200, c: 90)   // маркер вкладки під курсором
    static let dragTrail = SpringSpec(k: 700, c: 44)
    static let release = SpringSpec(k: 700, c: 32)     // кнопка-утримання відкочується

    static let all: [(name: String, spec: SpringSpec)] = [
        ("lead", lead), ("trail", trail), ("soft", soft), ("settle", settle), ("pop", pop), ("snap", snap),
        ("dragLead", dragLead), ("dragTrail", dragTrail), ("release", release),
    ]

    var zeta: Double { c / (2 * k.squareRoot()) }

    /// Скільки секунд пружина від 0 до 1 доходить до коридору ±2 % і лишається в ньому.
    func settleTime(tolerance: Double = 0.02) -> Double {
        var x = 0.0, v = 0.0, t = 0.0, last = 0.0
        let h = 0.0005
        while t < 3 {
            v += (-k * (x - 1) - c * v) * h
            x += v * h
            t += h
            if abs(x - 1) > tolerance { last = t }
        }
        return last
    }

    /// Максимальний переліт за ціль (частка ходу, 0,1 = 10 %).
    func overshoot() -> Double {
        var x = 0.0, v = 0.0, peak = 0.0
        let h = 0.0005
        for _ in 0..<4000 {
            v += (-k * (x - 1) - c * v) * h
            x += v * h
            peak = max(peak, x)
        }
        return max(0, peak - 1)
    }
}

/// Одна величина на пружині. Положення в пунктах або в частках (прозорість 0…1).
final class Spring {
    var x: Double
    var v = 0.0
    var target: Double
    var spec: SpringSpec
    var eps = 0.05

    init(_ x: Double, _ spec: SpringSpec, eps: Double = 0.05) {
        self.x = x; target = x; self.spec = spec; self.eps = eps
    }

    func jump(_ to: Double) { x = to; target = to; v = 0 }

    func step(_ dt: Double) {
        let h = dt / 4   // 4 підкроки на кадр: жорсткі пружини не вибухають
        for _ in 0..<4 {
            v += (-spec.k * (x - target) - spec.c * v) * h
            x += v * h
        }
    }

    var atRest: Bool { abs(x - target) < eps && abs(v) < eps * 50 }
}

/// Те, що годинник крокує кожен кадр. `step` повертає `true`, поки рух триває.
protocol Stepping: AnyObject {
    func step(_ dt: Double) -> Bool
}

private final class Run: Stepping {
    let body: (Double) -> Bool
    init(_ body: @escaping (Double) -> Bool) { self.body = body }
    func step(_ dt: Double) -> Bool { body(dt) }
}

/// Один годинник: рахує кадри, лише поки є що рухати (у спокої не будить процесор). У ручному режимі (знімки,
/// selftest) кадри не йдуть самі — їх подає `advance`.
final class MotionClock: NSObject {
    static let shared = MotionClock()
    private var items: [Stepping] = []
    private var link: CADisplayLink?
    private var timer: Timer?
    private var last: CFTimeInterval = 0
    var manual = false { didSet { if manual { sleep() } else if !items.isEmpty { wake() } } }

    var isRunning: Bool { !items.isEmpty }
    /// Чи крутиться справжній годинник кадрів (selftest: при «зменшити рух» — ні).
    var isTicking: Bool { link != nil || timer != nil }

    func start(_ s: Stepping) {
        if !items.contains(where: { $0 === s }) { items.append(s) }
        wake()
    }

    func stop(_ s: Stepping) { items.removeAll { $0 === s } }

    func advance(_ dt: Double) {
        let d = min(dt, 1.0 / 30)
        let current = items
        items = []
        var keep: [Stepping] = []
        for s in current where s.step(d) { keep.append(s) }
        items = keep + items   // що почали самі кроки — лишається
        if items.isEmpty { sleep() }
    }

    private func wake() {
        guard !manual, link == nil, timer == nil else { return }
        last = 0
        if let screen = NSScreen.main {
            let l = screen.displayLink(target: self, selector: #selector(frame(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        } else {
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.advance(1.0 / 60) }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private func sleep() {
        link?.invalidate(); link = nil
        timer?.invalidate(); timer = nil
    }

    @objc private func frame(_ l: CADisplayLink) {
        let dt = last == 0 ? 1.0 / 60 : l.timestamp - last
        last = l.timestamp
        advance(dt)
    }
}

enum Motion {
    /// Рух дозволений («Зменшити рух» вимкнено).
    static var on: Bool { !T.reduceMotion }
    static var clock: MotionClock { .shared }
    static var manual: Bool { get { clock.manual } set { clock.manual = newValue } }

    /// Крок за кроком, поки `body` повертає true.
    @discardableResult
    static func run(_ body: @escaping (Double) -> Bool) -> Stepping {
        let r = Run(body)
        clock.start(r)
        return r
    }

    /// Кадри за часом (без пружини): прозорість, спалахи, швидке закриття.
    static func timed(_ duration: Double, ease: @escaping (Double) -> Double = { 1 - pow(1 - $0, 3) },
                      apply: @escaping (Double) -> Void, done: (() -> Void)? = nil) {
        guard on, duration > 0 else { apply(1); done?(); return }
        var t = 0.0
        apply(0)
        run { dt in
            t += dt
            let p = min(1, t / duration)
            apply(ease(p))
            if p >= 1 { done?(); return false }
            return true
        }
    }

    /// Зміни шарів без неявних анімацій CoreAnimation: рухаємо лише ми.
    static func plain(_ f: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        f()
        CATransaction.commit()
    }

    /// Масштаб шару навколо точки `p` (у координатах шару), незалежно від того, де в шара точка прив'язки.
    static func scale(_ layer: CALayer, _ s: CGFloat, about p: CGPoint) -> CATransform3D {
        let dx = p.x - layer.anchorPoint.x * layer.bounds.width
        let dy = p.y - layer.anchorPoint.y * layer.bounds.height
        var t = CATransform3DMakeTranslation(dx, dy, 0)
        t = CATransform3DScale(t, s, s, 1)
        return CATransform3DTranslate(t, -dx, -dy, 0)
    }

    // MARK: панелі: розкриття й швидке закриття

    private final class Reveal: Stepping {
        let layer: CALayer
        let anchor: CGPoint
        let s: Spring
        let o = Spring(0, .soft, eps: 0.002)
        init(_ layer: CALayer, anchor: CGPoint, from: Double) {
            self.layer = layer; self.anchor = anchor
            s = Spring(from, .soft, eps: 0.0005)
            s.target = 1; o.target = 1
            apply()
        }
        func apply() {
            let p = CGPoint(x: anchor.x * layer.bounds.width, y: anchor.y * layer.bounds.height)
            Motion.plain {
                layer.transform = Motion.scale(layer, CGFloat(s.x), about: p)
                layer.opacity = Float(max(0, min(1, o.x)))
            }
        }
        func step(_ dt: Double) -> Bool {
            s.step(dt); o.step(dt)
            if s.atRest && o.atRest {
                Motion.plain { layer.transform = CATransform3DIdentity; layer.opacity = 1 }
                return false
            }
            apply()
            return true
        }
    }

    /// Панель розкривається від краю `anchor` (0…1 у її власних координатах): scale 0,98→1 + fade, пружина `soft`.
    static func reveal(_ v: NSView, anchor: CGPoint, from: Double = 0.98) {
        guard on else { return }
        v.wantsLayer = true
        guard let layer = v.layer else { return }
        v.layoutSubtreeIfNeeded()
        clock.start(Reveal(layer, anchor: anchor, from: from))
    }

    /// Кольорова накладка — справжній під-вид, а не голий CALayer: свої підшари в шарі виду AppKit показує не завжди
    /// (перевірено записом вікна: зелений спалах пілюлі не малювався). Кліки проходять крізь неї.
    final class Wash: NSView {
        init(frame: NSRect, color: NSColor, radius: CGFloat = 0) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = color.cgColor
            layer?.cornerRadius = radius
            alphaValue = 0
            autoresizingMask = [.width, .height]
        }
        required init?(coder: NSCoder) { fatalError() }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }

    private final class Ghost: NSImageView {
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }

    /// Закриття швидше за відкриття (90 мс, без пружини): знімок панелі гасне на місці, а справжню панель можна ховати
    /// одразу. Викликати ДО `isHidden = true`.
    static func ghostOut(_ v: NSView, anchor: CGPoint, duration: Double = 0.09) {
        guard on, !v.isHidden, v.window != nil, let host = v.superview,
              v.bounds.width > 4, v.bounds.height > 4,
              let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        let image = NSImage(size: v.bounds.size)
        image.addRepresentation(rep)
        let g = Ghost(frame: v.frame)
        g.image = image
        g.imageScaling = .scaleAxesIndependently
        g.wantsLayer = true
        host.addSubview(g, positioned: .above, relativeTo: v)
        timed(duration, ease: { $0 }, apply: { t in
            g.alphaValue = CGFloat(1 - t)
            if let layer = g.layer {
                let p = CGPoint(x: anchor.x * layer.bounds.width, y: anchor.y * layer.bounds.height)
                plain { layer.transform = scale(layer, CGFloat(1 - 0.015 * t), about: p) }
            }
        }, done: { g.removeFromSuperview() })
    }

    // MARK: зсув вмісту при вході в теку

    private final class Slide: Stepping {
        let view: NSView
        let x: Spring
        let o: Spring
        init(_ view: NSView, dx: Double, from opacity: Double) {
            self.view = view
            x = Spring(dx, .soft)
            o = Spring(opacity, .soft, eps: 0.002)
            x.target = 0; o.target = 1
            apply()
        }
        func apply() {
            guard let layer = view.layer else { return }
            Motion.plain {
                layer.transform = CATransform3DMakeTranslation(CGFloat(x.x), 0, 0)
                layer.opacity = Float(max(0, min(1, o.x)))
            }
        }
        func step(_ dt: Double) -> Bool {
            x.step(dt); o.step(dt)
            if x.atRest && o.atRest {
                Motion.plain { view.layer?.transform = CATransform3DIdentity; view.layer?.opacity = 1 }
                Motion.slides.removeObject(forKey: view)
                return false
            }
            apply()
            return true
        }
    }
    private static let slides = NSMapTable<NSView, Slide>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    /// Вміст заїжджає на `dx` пт і проявляється. Нова навігація посеред руху стартує з поточної прозорості (≥ 0,35):
    /// швидке гортання не мигає.
    static func slideIn(_ v: NSView, dx: CGFloat) {
        guard on else { return }
        v.wantsLayer = true
        guard v.layer != nil else { return }
        let running = slides.object(forKey: v)
        let o0 = max(0.35, running.map { $0.o.x } ?? 0.35)
        let s = Slide(v, dx: Double(dx), from: o0)
        slides.setObject(s, forKey: v)
        clock.start(s)
    }

    // MARK: файл «сів» у панель

    /// Рядок сідає з легким перельотом (`settle`) і спалахує бурштином: рухаємо лише transform шару рядка, спалах —
    /// накладка під клітинками.
    static func land(_ row: NSView, rise: CGFloat = 9, flash color: NSColor) {
        guard on else { return }
        row.wantsLayer = true
        guard let layer = row.layer else { return }
        row.subviews.filter { $0 is Wash }.forEach { $0.removeFromSuperview() }
        let glow = Wash(frame: row.bounds, color: color)
        row.addSubview(glow, positioned: .below, relativeTo: row.subviews.first)
        let y = Spring(Double(-rise), .settle)
        y.target = 0
        var t = 0.0
        func apply() {
            let f = min(1, t / 0.7)
            plain { layer.transform = CATransform3DMakeTranslation(0, CGFloat(y.x), 0) }
            glow.alphaValue = CGFloat(0.38 * pow(1 - f, 2))
        }
        apply()
        run { dt in
            y.step(dt); t += dt
            apply()
            if t >= 0.7 && y.atRest {
                plain { layer.transform = CATransform3DIdentity }
                glow.removeFromSuperview()
                return false
            }
            return true
        }
    }
}

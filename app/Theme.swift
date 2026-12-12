// «Монтажна»: graphite, one amber accent, mono digits.
import AppKit

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

enum T {
    // Roles come from the core palette (T15): dark «Монтажна» as before, or the light «паперова» one.
    private static var tokens: [String: NSColor] = [:]
    private static var accentHex: UInt32 = 0xf4b43c
    private(set) static var isLight = false
    private(set) static var palette: PaletteDef?

    static func hex(_ s: String) -> UInt32 { UInt32(s.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0 }
    private static func c(_ role: String, _ fallback: UInt32) -> NSColor { tokens[role] ?? NSColor(hex: fallback) }

    /// Rereads the palette and the look settings. Called at launch and after every «Вигляд» change.
    static func reload() {
        if palette == nil { palette = Core.settingsPalette() }
        let look = Prefs.s.look
        switch look.theme {
        case "light": isLight = true
        case "dark": isLight = false
        default: isLight = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
        }
        let set = (isLight ? palette?.light : palette?.dark) ?? [:]
        tokens = set.mapValues { NSColor(hex: hex($0)) }
        let a = palette?.accents.first { $0.id == look.accent } ?? palette?.accents.first
        accentHex = a.map { hex(isLight ? $0.light : $0.dark) } ?? 0xf4b43c
        fontScale = CGFloat(look.font) / 13
        family = look.family
        density = look.density == "compact" ? 0.86 : (look.density == "roomy" ? 1.15 : 1)
    }

    static var bg: NSColor { c("bg", 0x121314) }
    static var chrome: NSColor { c("chrome", 0x0c0d0e) }
    static var field: NSColor { c("field", 0x1c1d20) }
    static var hover: NSColor { c("hover", 0x232428) }
    static var cassette: NSColor { c("cassette", 0x141518) }
    /// Floating boxes (search, ⌘P).
    static var panel: NSColor { c("panel", 0x16171a) }
    static var fg: NSColor { c("fg", 0xecebe6) }
    static var fg2: NSColor { c("fg2", 0xb9b7af) }
    static var muted: NSColor { c("muted", 0x84827b) }
    static var off: NSColor { c("off", 0x55534e) }
    static var accent: NSColor { NSColor(hex: accentHex) }
    /// The accent a little lighter (dark theme) or darker (light theme), for hover on accent buttons.
    static var accentHover: NSColor { mix(accentHex, isLight ? 0x000000 : 0xffffff, 0.18) }
    static var onAccent: NSColor { c("onAccent", 0x17130a) }
    static var line: NSColor { c("line", 0x25262a) }
    static var lineSoft: NSColor { c("lineSoft", 0x1d1e21) }
    /// Borders of floating boxes.
    static var border: NSColor { isLight ? NSColor(hex: 0xcfcabf) : NSColor(hex: 0x34353a) }
    static var track: NSColor { c("track", 0x2a2b2f) }
    /// Selection: a tint of the accent over the background (amber on dark = exactly as before T15).
    static var sel: NSColor { isAmberDark ? NSColor(hex: 0x2b2414) : mix(hex(bgHex), accentHex, isLight ? 0.2 : 0.11) }
    static var selFg: NSColor { isAmberDark ? NSColor(hex: 0xffe2a6) : (isLight ? fg : mix(accentHex, 0xffffff, 0.55)) }
    static var selSide: NSColor { isAmberDark ? NSColor(hex: 0x22201b) : mix(hex(bgHex), accentHex, isLight ? 0.12 : 0.06) }
    static var ok: NSColor { c("ok", 0x7fd49a) }
    static var bad: NSColor { c("bad", 0xff8a7a) }

    private static var isAmberDark: Bool { !isLight && accentHex == 0xf4b43c }
    private static var bgHex: String { (isLight ? palette?.light["bg"] : palette?.dark["bg"]) ?? "#121314" }
    static func mix(_ a: UInt32, _ b: UInt32, _ t: CGFloat) -> NSColor {
        func ch(_ x: UInt32, _ s: UInt32) -> CGFloat { CGFloat((x >> s) & 0xff) / 255 }
        let m = { (s: UInt32) in ch(a, s) + (ch(b, s) - ch(a, s)) * t }
        return NSColor(srgbRed: m(16), green: m(8), blue: m(0), alpha: 1)
    }

    /// Motion: the drawer slide (T12) and short fades. `reduceMotion` follows the «Вигляд» setting, else macOS.
    static let motion = (drawer: 0.28, fade: 0.18)
    static var reduceMotion: Bool {
        switch Prefs.s.look.motion {
        case "reduce": return true
        case "full": return false
        default: return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    }

    /// Font size (11–16, 13 = as before) and row density scale every size and row height.
    private(set) static var fontScale: CGFloat = 1
    private(set) static var density: CGFloat = 1
    static func row(_ h: CGFloat) -> CGFloat { (h * density * max(fontScale, 0.9)).rounded() }

    static func ui(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { face(family, size * fontScale, weight) }
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedSystemFont(ofSize: size * fontScale, weight: weight) }
    /// Звичайний шрифт, але цифри однієї ширини (розмір, дата, тривалість, відсотки не «пливуть» при зміні).
    static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { face(family, size * fontScale, weight, tabular: true) }

    // MARK: typeface (Налаштування → Вигляд → Шрифт)

    private(set) static var family = "inter"
    static let families: [(id: String, name: String)] = [
        ("inter", "Inter"), ("system", "Системний"), ("fixel", "Fixel"), ("rounded", "Округлий"), ("serif", "Антиква"),
    ]
    private static var faces: [String: NSFont] = [:]
    /// Fixel ships inside the app (assets/fonts, OFL).
    private static let fixel: CTFontDescriptor? = {
        guard let url = Bundle.main.url(forResource: "FixelVariable", withExtension: "ttf", subdirectory: "Fonts") else { return nil }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor])?.first
    }()

    /// One face of a typeface; anything missing on this Mac falls back to the system font.
    static func face(_ family: String, _ size: CGFloat, _ weight: NSFont.Weight, tabular: Bool = false) -> NSFont {
        let key = "\(family)|\(size)|\(weight.rawValue)|\(tabular)"
        if let f = faces[key] { return f }
        let system = tabular ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        var font: NSFont?
        switch family {
        case "inter":
            let style = weight.rawValue >= NSFont.Weight.semibold.rawValue ? "SemiBold" : weight.rawValue >= NSFont.Weight.medium.rawValue ? "Medium" : "Regular"
            font = NSFont(name: "Inter-\(style)", size: size)
        case "fixel":
            // Fixel has no equal-width digits: number columns stay in the system font.
            if !tabular, let base = fixel {
                let w: CGFloat = weight.rawValue >= NSFont.Weight.semibold.rawValue ? 600 : weight.rawValue >= NSFont.Weight.medium.rawValue ? 500 : 400
                let d = CTFontDescriptorCreateCopyWithVariation(base, NSNumber(value: 0x77676874), w)   // 'wght'
                font = CTFontCreateWithFontDescriptor(d, size, nil) as NSFont
            }
        case "rounded", "serif":
            let design: NSFontDescriptor.SystemDesign = family == "rounded" ? .rounded : .serif
            font = NSFont.systemFont(ofSize: size, weight: weight).fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) }
        default: break
        }
        if tabular, let f = font {
            let d = f.fontDescriptor.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                                                          NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
            font = NSFont(descriptor: d, size: size) ?? f
        }
        let out = font ?? system
        faces[key] = out
        return out
    }

    /// Проміжний колір між двома (у sRGB, разом з прозорістю): для плавного hover.
    static func lerp(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        guard let x = a.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return t < 0.5 ? a : b }
        // Прозорий колір не тягне свій «чорний» RGB: бере RGB іншого кінця.
        let (ax, ay) = (x.alphaComponent, y.alphaComponent)
        let from = ax == 0 ? y : x, to = ay == 0 ? x : y
        let m = { (f: CGFloat, g: CGFloat) in f + (g - f) * t }
        return NSColor(srgbRed: m(from.redComponent, to.redComponent), green: m(from.greenComponent, to.greenComponent),
                       blue: m(from.blueComponent, to.blueComponent), alpha: m(ax, ay))
    }

    static let sizeFmt: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; f.allowsNonnumericFormatting = false; return f
    }()
    static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "dd.MM.yy  HH:mm"; return f
    }()
    static let dayFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "dd.MM"; return f
    }()
    static func size(_ b: UInt64) -> String { sizeFmt.string(fromByteCount: Int64(b)) }
    /// Exact number with thin no-break groups: 30 134, not 30134.
    static func num(_ n: Int) -> String { numFmt.string(from: NSNumber(value: n)) ?? "\(n)" }
    private static let numFmt: NumberFormatter = {
        let f = NumberFormatter(); f.numberStyle = .decimal; f.groupingSeparator = "\u{00A0}"; f.usesGroupingSeparator = true; return f
    }()
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()
    /// File dates: «Сьогодні 15:07», «Вчора 14:35», otherwise «02.12.26 22:16».
    static func when(_ t: Int64) -> String {
        let (day, time) = whenParts(t)
        return day + " " + time
    }
    static func whenParts(_ t: Int64) -> (String, String) {
        let d = Date(timeIntervalSince1970: TimeInterval(t)), cal = Calendar.current
        let day = cal.isDateInToday(d) ? "Сьогодні" : cal.isDateInYesterday(d) ? "Вчора" : dayYearFmt.string(from: d)
        return (day, timeFmt.string(from: d))
    }
    private static let dayYearFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "dd.MM.yy"; return f
    }()
    /// The same date for a list column: the time starts at one tab stop, so it stays in one column
    /// with a proportional font (the day part «Сьогодні» and «02.12.26» are not the same width).
    static func whenColumn(_ t: Int64, font: NSFont) -> NSAttributedString {
        let (day, time) = whenParts(t)
        let widest = ["Сьогодні", "00.00.00"].map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 60
        let p = NSMutableParagraphStyle()
        p.tabStops = [NSTextTab(textAlignment: .left, location: (widest + 10).rounded())]
        p.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: day + "\t" + time, attributes: [.font: font, .paragraphStyle: p])
    }
}

func label(_ text: String, _ font: NSFont = T.ui(13), _ color: NSColor = T.fg) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = font; l.textColor = color; l.lineBreakMode = .byTruncatingMiddle
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

func symbol(_ name: String, _ size: CGFloat = 14, _ color: NSColor = T.muted) -> NSImageView {
    let v = NSImageView()
    v.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
    v.contentTintColor = color
    v.translatesAutoresizingMaskIntoConstraints = false
    return v
}

/// Segmented switches: the chosen segment in graphite, not the system blue (blue is foreign to «Монтажна»;
/// amber under white text would not read).
func calmSegments(_ s: NSSegmentedControl) {
    s.selectedSegmentBezelColor = T.isLight ? NSColor(hex: 0x3a3b3f) : NSColor(hex: 0x4a4b51)
}

/// A plain view with a background colour.
class Fill: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    init(_ c: NSColor) { color = c; super.init(frame: .zero); translatesAutoresizingMaskIntoConstraints = false }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) { color.setFill(); bounds.fill() }
}

/// Clickable view without button chrome.
/// `springy` (кнопки тулбара, T29): hover і натискання — коротка пружина `snap` (колір напливає, кнопка стискається до 0,94).
class Hit: NSView, Stepping {
    var onClick: (() -> Void)?
    var hoverColor: NSColor?
    var baseColor: NSColor = .clear { didSet { needsDisplay = true } }
    var radius: CGFloat = 4
    var springy = false { didSet { if springy { wantsLayer = true } } }
    private let hov = Spring(0, .snap, eps: 0.002)
    private let prs = Spring(0, .snap, eps: 0.002)
    private var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            if springy && Motion.on { hov.target = hovering ? 1 : 0; if !hovering { prs.target = 0 }; MotionClock.shared.start(self) }
            else { hov.jump(hovering ? 1 : 0) }
            needsDisplay = true
        }
    }
    override init(frame: NSRect) { super.init(frame: frame); translatesAutoresizingMaskIntoConstraints = false }
    required init?(coder: NSCoder) { fatalError() }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { hovering = true }
    override func mouseExited(with e: NSEvent) { hovering = false }
    override func mouseUp(with e: NSEvent) {
        press(false)
        if bounds.contains(convert(e.locationInWindow, from: nil)) { onClick?() }
    }
    override func mouseDown(with e: NSEvent) { press(true) }
    private func press(_ on: Bool) {
        guard springy else { return }
        if Motion.on { prs.target = on ? 1 : 0; MotionClock.shared.start(self) } else { prs.jump(0) }
    }
    func step(_ dt: Double) -> Bool {
        hov.step(dt); prs.step(dt)
        let rest = hov.atRest && prs.atRest
        if rest { hov.jump(hov.target); prs.jump(prs.target) }
        if let layer {
            let s = 1 - 0.06 * CGFloat(prs.x)
            Motion.plain { layer.transform = Motion.scale(layer, s, about: CGPoint(x: bounds.midX, y: bounds.midY)) }
        }
        needsDisplay = true
        return !rest
    }
    /// For the selftest: how far hover and press have gone (0…1).
    var springState: (hover: Double, press: Double) { (hov.x, prs.x) }
    /// Right-click menu, built when needed.
    var contextMenu: (() -> NSMenu?)?
    override func rightMouseDown(with e: NSEvent) {
        if let m = contextMenu?() { NSMenu.popUpContextMenu(m, with: e, for: self) } else { super.rightMouseDown(with: e) }
    }
    override func draw(_ r: NSRect) {
        let c: NSColor
        if springy { c = T.lerp(baseColor, hoverColor ?? baseColor, CGFloat(max(0, min(1, hov.x)))) }
        else { c = hovering ? (hoverColor ?? baseColor) : baseColor }
        c.setFill(); NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    // MARK: accessibility (package 11): a Hit is a button for VoiceOver and, with macOS «Keyboard navigation» on,
    // for the keyboard too — Tab reaches it, Space/Return press it, the system focus ring shows where you are.

    /// What VoiceOver says; nil = the labels inside, else the first sentence of the tooltip.
    var accessibleName: String?
    override func isAccessibilityElement() -> Bool { onClick != nil || contextMenu != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? {
        if let accessibleName { return accessibleName }
        let texts = subviews.compactMap { ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }
        if !texts.isEmpty { return texts.joined(separator: ", ") }
        return toolTip?.components(separatedBy: "\n").first?.components(separatedBy: ". ").first
    }
    override func accessibilityHelp() -> String? { toolTip }
    /// Labels and icons inside are read as the button's name; nested buttons (⏏ on a cassette) stay reachable.
    override func accessibilityChildren() -> [Any]? { subviews.filter { $0 is Hit } }
    override func accessibilityPerformPress() -> Bool {
        guard let onClick else { return false }
        onClick(); return true
    }
    override func accessibilityPerformShowMenu() -> Bool {
        guard let m = contextMenu?() else { return false }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height), in: self)
        return true
    }
    override var acceptsFirstResponder: Bool { onClick != nil && NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill() }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 49, 36, 76: onClick?()                              // Space, Return, Enter
        case 46 where e.modifierFlags.contains(.control): _ = accessibilityPerformShowMenu()  // ⌃M — menu
        default: super.keyDown(with: e)
        }
    }
}

/// Secondary windows (Дублікати, Місце на дисках, Що змінилось, Налаштування): Esc closes, ⌘W closes this window
/// (not a tab of the main one), and on opening the keyboard lands in the first list, so the window works without a mouse.
final class ToolWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
    override func becomeKey() {
        super.becomeKey()
        guard firstResponder === self, let content = contentView, let first = ToolWindow.firstList(in: content) else { return }
        makeFirstResponder(first)
    }
    static func firstList(in v: NSView) -> NSView? {
        if (v is NSTableView || v is NSCollectionView), !v.isHiddenOrHasHiddenAncestor { return v }
        for s in v.subviews { if let f = firstList(in: s) { return f } }
        return nil
    }
}

/// Галочка в кольорі акценту (бурштин), а не системна синя. Це той самий чекбокс `NSButton` — клавіатура, VoiceOver і
/// стан ті самі, замінено лише дві картинки (вони малюються щоразу, тож ідуть за темою й акцентом з налаштувань).
func checkBox(_ title: String, target: AnyObject? = nil, action: Selector? = nil) -> NSButton {
    let b = NSButton(checkboxWithTitle: title, target: target, action: action)
    b.image = checkArt(false)
    b.alternateImage = checkArt(true)
    return b
}

func checkArt(_ on: Bool) -> NSImage {
    // 16 пт квадрат і 3 пт відступу до підпису.
    let img = NSImage(size: NSSize(width: 19, height: 16), flipped: false) { _ in
        let box = NSBezierPath(roundedRect: NSRect(x: 0.5, y: 0.5, width: 15, height: 15), xRadius: 4, yRadius: 4)
        if on {
            T.accent.setFill(); box.fill()
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: 4, y: 8.2)); tick.line(to: NSPoint(x: 6.9, y: 5.2)); tick.line(to: NSPoint(x: 12, y: 11))
            tick.lineWidth = 2; tick.lineCapStyle = .round; tick.lineJoinStyle = .round
            T.onAccent.setStroke(); tick.stroke()
        } else {
            T.field.setFill(); box.fill()
            T.muted.setStroke(); box.lineWidth = 1; box.stroke()
        }
        return true
    }
    img.cacheMode = .never
    return img
}

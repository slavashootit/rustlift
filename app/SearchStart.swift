// What the search panel shows before a request (or when nothing was found): recent requests and examples to click.
import AppKit

final class SearchStart: NSView {
    var onPick: ((String) -> Void)?
    private let stack = NSStackView()

    static let examples: [(String, String)] = [
        ("великі відео", "важкі ролики на всіх дисках"),
        ("фото за вчора", "дата словами: «вчора», «1 грудня»"),
        ("договір", "слово з назви файлу"),
        ("музика wav", "вид і формат"),
        ("відео на kingston", "лише на одному диску, навіть відключеному"),
    ]

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `nothing` = a request found nothing: only the examples, under a different heading.
    func show(history: [String], nothing: Bool) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let recent = nothing ? [] : Array(history.prefix(4))
        if !recent.isEmpty {
            section("Нещодавні")
            recent.forEach { row("clock.arrow.circlepath", $0, "") }
        }
        section(nothing ? "Спробуй інакше" : "Можна писати словами", gap: !recent.isEmpty)
        Self.examples.forEach { row("magnifyingglass", $0.0, $0.1) }
        isHidden = false
    }

    private func section(_ title: String, gap: Bool = false) {
        if gap, let last = stack.arrangedSubviews.last { stack.setCustomSpacing(14, after: last) }
        let box = NSView(); box.translatesAutoresizingMaskIntoConstraints = false
        let l = label(title, T.ui(11.5, .semibold), T.muted)
        box.addSubview(l)
        stack.addArrangedSubview(box)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 24), box.widthAnchor.constraint(equalTo: stack.widthAnchor),
            l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10), l.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
    }

    private func row(_ icon: String, _ query: String, _ about: String) {
        let h = Hit()
        h.hoverColor = T.hover
        h.radius = 6
        h.onClick = { [weak self] in self?.onPick?(query) }
        h.accessibleName = "Шукати «\(query)»"
        let i = symbol(icon, 12, T.muted)
        let q = label(query, T.ui(13), T.fg)
        let a = label(about, T.ui(11.5), T.muted)
        a.lineBreakMode = .byTruncatingTail
        q.setContentCompressionResistancePriority(.required, for: .horizontal)
        [i, q, a].forEach(h.addSubview)
        stack.addArrangedSubview(h)
        NSLayoutConstraint.activate([
            h.heightAnchor.constraint(equalToConstant: 30), h.widthAnchor.constraint(equalTo: stack.widthAnchor),
            i.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 12), i.centerYAnchor.constraint(equalTo: h.centerYAnchor),
            i.widthAnchor.constraint(equalToConstant: 18),
            q.leadingAnchor.constraint(equalTo: i.trailingAnchor, constant: 10), q.centerYAnchor.constraint(equalTo: h.centerYAnchor),
            a.leadingAnchor.constraint(equalTo: q.trailingAnchor, constant: 14), a.firstBaselineAnchor.constraint(equalTo: q.firstBaselineAnchor),
            a.trailingAnchor.constraint(lessThanOrEqualTo: h.trailingAnchor, constant: -12),
        ])
    }
}

/// A file name with the typed words painted in the accent: the eye finds why this file is in the list.
func highlighted(_ name: String, words: [String], font: NSFont, color: NSColor) -> NSAttributedString {
    let p = NSMutableParagraphStyle()
    p.lineBreakMode = .byTruncatingMiddle
    let s = NSMutableAttributedString(string: name, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
    let ns = name as NSString
    for w in words where w.count >= 2 {
        var from = 0
        while from < ns.length {
            let r = ns.range(of: w, options: [.caseInsensitive], range: NSRange(location: from, length: ns.length - from))
            if r.location == NSNotFound { break }
            s.addAttribute(.foregroundColor, value: T.accent, range: r)
            from = r.location + max(r.length, 1)
        }
    }
    return s
}

/// `Rustlift --snapshot-search <prefix>`: the panel off screen over the real catalogs, empty and with results.
func searchSnapshot(prefix: String) {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    Core.indexInit()
    T.reload()
    for (suffix, query) in [("-empty", ""), ("-results", "договір"), ("-nothing", "щгшщгшщгш")] {
        let sc = SearchController()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 540), styleMask: [.borderless], backing: .buffered, defer: false)
        let root = Fill(T.bg)
        w.contentView = root
        root.addSubview(sc.panel)
        sc.panel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([sc.panel.topAnchor.constraint(equalTo: root.topAnchor), sc.panel.bottomAnchor.constraint(equalTo: root.bottomAnchor),
                                     sc.panel.leadingAnchor.constraint(equalTo: root.leadingAnchor), sc.panel.trailingAnchor.constraint(equalTo: root.trailingAnchor)])
        sc.snapshot(query)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))
        root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
        guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { continue }
        root.cacheDisplay(in: root.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: prefix + suffix + ".png"))
    }
}

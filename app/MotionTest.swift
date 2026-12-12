// T29: selftest of the motion — numbers of the springs, «зменшити рух» (nothing moves), the gliding selection, the tab pill,
// the hold-to-confirm button, grey rows for slow folders, the size bar. Runs on a manual clock (no real time passes).
import AppKit

func t29Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let fm = FileManager.default
    let dir = base.appendingPathComponent("T29/Тека"), sub = dir.appendingPathComponent("Вкладена")
    try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
    for i in 1...14 { fm.createFile(atPath: dir.appendingPathComponent(String(format: "файл_%02d.dat", i)).path, contents: Data(repeating: 7, count: i * 1000)) }
    let old = Prefs.s
    Prefs.load(base.appendingPathComponent("T29/settings.json").path)
    func setMotion(_ m: String) { Prefs.update("look") { $0.look.motion = m } }
    defer { Prefs.load(Core.settingsFile); Motion.manual = false }
    _ = old

    // 1. The numbers: every role settles in 40…240 ms, is under-damped (a spring, not an ease), roles are named.
    var bad: [String] = []
    for (name, spec) in SpringSpec.all {
        let t = spec.settleTime()
        if !(t >= 0.04 && t <= 0.24) { bad.append("\(name) \(Int(t * 1000)) мс") }
        if spec.zeta >= 1 { bad.append("\(name) ζ=\(spec.zeta)") }
    }
    let ui = ["lead", "trail", "soft", "snap"].map { n in SpringSpec.all.first { $0.name == n }!.spec.settleTime() }
    check("T29 пружини: час сідання кожної ролі 40…240 мс, видимий рух 120–220 мс, ζ < 1",
          bad.isEmpty && ui.allSatisfy { $0 <= 0.22 } && SpringSpec.lead.settleTime() < SpringSpec.trail.settleTime(),
          bad.isEmpty ? SpringSpec.all.map { "\($0.name) \(Int($0.spec.settleTime() * 1000)) мс" }.joined(separator: ", ") : bad.joined(separator: ", "))
    check("T29 переліт: settle/pop з помітним перельотом; ребра виділення й вкладки — менше 1 % (без хитання на довгому стрибку)", SpringSpec.settle.overshoot() > 0.08 && SpringSpec.lead.overshoot() < 0.01 && SpringSpec.trail.overshoot() < 0.01 && SpringSpec.snap.overshoot() < 0.03,
          "settle \(Int(SpringSpec.settle.overshoot() * 100)) %, lead \(Int(SpringSpec.lead.overshoot() * 100)) %")

    // 2. Digits of one width.
    let w1 = ("1111" as NSString).size(withAttributes: [.font: T.digits(11.5)]).width, w2 = ("8888" as NSString).size(withAttributes: [.font: T.digits(11.5)]).width
    let p1 = ("1111" as NSString).size(withAttributes: [.font: T.ui(11.5)]).width, p2 = ("8888" as NSString).size(withAttributes: [.font: T.ui(11.5)]).width
    check("T29 цифри: однакова ширина (tabular figures) у статусі, пілюлі й черзі", abs(w1 - w2) < 0.01 && abs(p1 - p2) > 0.01, "digits \(w1)/\(w2), звичайний \(p1)/\(p2)")

    // 3. «Зменшити рух»: nothing moves, nothing ticks.
    setMotion("reduce")
    // Earlier selftests may have left animations on the clock (no run loop turns here): let them run out first.
    Motion.manual = true
    for _ in 0..<120 { MotionClock.shared.advance(1.0 / 30) }
    Motion.manual = false
    let bar = StretchBar(vertical: true, color: T.sel)
    bar.cross = (0, 100)
    bar.move(0, 28, animated: false)
    bar.move(100, 128, animated: true)
    let host = Fill(T.bg)
    host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    host.wantsLayer = true
    let panel = Fill(T.panel); panel.frame = NSRect(x: 20, y: 20, width: 200, height: 100); host.addSubview(panel)
    let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    win.contentView = host
    Motion.reveal(panel, anchor: CGPoint(x: 0.5, y: 1))
    Motion.ghostOut(panel, anchor: CGPoint(x: 0.5, y: 1))
    Motion.slideIn(panel, dx: 24)
    let quiet = !MotionClock.shared.isTicking
    let hb0 = HoldButton(title: "Тест")
    hb0.begin(); hb0.end()
    check("T29 «зменшити рух»: смужка стрибає, панелі без анімації, годинник не крутиться, утримання відкочується одразу",
          bar.frame.minY == 100 && bar.frame.height == 28 && !bar.isMoving && quiet && hb0.fraction == 0
            && panel.layer?.opacity ?? 1 == 1 && (panel.layer?.transform ?? CATransform3DIdentity).m41 == 0,
          "кадр смужки \(bar.frame), годинник \(quiet ? "спить" : "ЙДЕ")")
    MotionClock.shared.advance(1.0)   // let whatever a start may have left run out

    // 4. Full motion on the manual clock.
    setMotion("full")
    Motion.manual = true
    func run(_ ms: Int) { for _ in 0..<(ms * 60 / 1000) { MotionClock.shared.advance(1.0 / 60) } }
    let g = StretchBar(vertical: true, color: T.sel)
    g.cross = (0, 100)
    g.move(0, 28, animated: false)
    g.move(112, 140, animated: true)       // moving down: the lower edge leads, the upper trails behind
    run(50)
    let mid = g.current
    run(400)
    let end = g.current
    check("T29 виділення ковзає: нижнє ребро (у бік руху) попереду, верхнє наздоганяє, за 0,4 с — на місці",
          mid.1 > 28 && (mid.1 - 28) > (mid.0 - 0) && mid.0 > 0 && abs(end.0 - 112) < 0.5 && abs(end.1 - 140) < 0.5 && !g.isMoving,
          "через 50 мс верх \(Int(mid.0)) низ \(Int(mid.1)), потім \(Int(end.0))…\(Int(end.1))")
    g.move(0, 28, animated: true)         // back up: the upper edge leads
    run(50)
    let up = g.current
    check("T29 виділення вгору: верхнє ребро веде", (112 - up.0) > (140 - up.1) && up.0 < 112, "верх \(Int(up.0)) низ \(Int(up.1))")
    run(400)

    // 5. The pane: the selection is one bar for a run of rows, the rows paint no background of their own.
    let win2 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    let pane = Pane(start: dir)
    win2.contentView = pane
    pane.load()
    pane.layoutSubtreeIfNeeded()
    pane.selectRows([2]); run(400)
    let g1 = pane.glideState
    pane.selectRows([8]); run(30)
    let g2 = pane.glideState
    run(400)
    let g3 = pane.glideState
    check("T29 список: виділення — одна смужка під рядками, що їде від рядка до рядка і зупиняється на новому",
          g1.placed && g1.on && !g1.hidden && abs(g1.frame.minY - pane.rowRect(2).minY) < 0.5
            && g2.moving && g2.frame.minY > pane.rowRect(2).minY && abs(g3.frame.minY - pane.rowRect(8).minY) < 0.5 && abs(g3.frame.height - pane.rowRect(8).height) < 0.5,
          "рядок 2 → \(Int(g1.frame.minY)), на ходу \(Int(g2.frame.minY)), рядок 8 → \(Int(g3.frame.minY))")
    pane.selectRows([3, 6]); run(100)
    let torn = pane.glideState
    pane.selectRows([4, 5, 6]); run(400)
    let run3 = pane.glideState
    check("T29 розірване виділення (⌘-клік) малюють самі рядки, суцільне — смужка", torn.hidden && !torn.on && run3.on && !run3.hidden && abs(run3.frame.height - 3 * pane.rowRect(4).height) < 0.5,
          "розірване: смужка \(torn.hidden ? "сховано" : "є"), суцільне 3 рядки: висота \(Int(run3.frame.height))")

    // A file that arrived: its row is shifted and washed amber, then back in place with the wash gone.
    let some = pane.entries[5].path
    let landed = pane.landNow([some])
    let rowView = pane.rowViewForTest(5)
    let y0 = rowView?.layer?.transform.m42 ?? 0
    let washed = rowView?.subviews.contains { $0 is Motion.Wash && $0.alphaValue > 0.2 } ?? false
    run(900)
    check("T29 новий файл «сідає»: рядок зсунутий і підсвічений бурштином, потім на місці, накладка прибрана",
          landed == 1 && abs(y0) > 5 && washed && rowView?.layer?.transform.m42 == 0 && !(rowView?.subviews.contains { $0 is Motion.Wash } ?? true),
          "рядків \(landed), зсув \(Int(y0)) пт, накладка \(washed ? "є" : "нема")")

    // The finished job's pill: a tick and a green wash that goes away.
    let pill = ActivityPill(text: StatusLabel(), bar: ProgressBar())
    pill.frame = NSRect(x: 0, y: 0, width: 460, height: 34)
    pill.apply(visible: true, running: true, showBar: true, more: 0)
    pill.apply(visible: true, running: false, showBar: false, more: 0, finished: true)
    let green = pill.subviews.contains { $0 is Motion.Wash && $0.alphaValue > 0.15 }
    run(900)
    check("T29 пілюля: по завершенні галочка й зелений спалах, потім спалах зникає", pill.isDone && green && !pill.subviews.contains { $0 is Motion.Wash },
          "спалах \(green ? "був" : "НЕ було")")

    // 6. Tabs: the pill goes to the new tab (stretching), not jumping; a changed title or resize puts it in place.
    pane.setTabs([dir, sub, base])
    pane.layoutSubtreeIfNeeded(); run(400)
    let s0 = pane.tabPillState, f0 = pane.tabButtonFrame(0)!
    pane.selectTab(2); pane.layoutSubtreeIfNeeded(); run(30)
    let s1 = pane.tabPillState
    let widths = pane.tabAccentWidths
    check("T29 вкладки: бурштинова риска того самого розміру, що й підкладка, і посеред руху", abs(widths.accent - widths.pill) < 0.5,
          "на ходу риска \(Int(widths.accent)), підкладка \(Int(widths.pill))")
    run(400)
    let s2 = pane.tabPillState, f2 = pane.tabButtonFrame(2)!
    check("T29 вкладки: підкладка активної пливе до нової вкладки й зупиняється точно на ній",
          s0.placed && abs(s0.lo - f0.minX) < 0.5 && abs(s2.lo - f2.minX) < 0.5 && abs(s2.hi - f2.maxX) < 0.5 && !s2.moving && s1.lo != s0.lo,
          "вкладка 0 \(Int(f0.minX)), вкладка 2 \(Int(f2.minX))…\(Int(f2.maxX)), підкладка \(Int(s2.lo))…\(Int(s2.hi))")
    pane.showDropMarker(atX: f0.minX + 4)
    run(20)
    pane.showDropMarker(atX: f2.maxX + 30)
    run(30)
    let shown = pane.dropMarkerShown
    pane.hideDropMarker()
    check("T29 перетягування вкладки: маркер місця з'являється й ховається", shown && !pane.dropMarkerShown, "")

    // 7. Slide in when entering a folder: starts shifted and at least 35 % visible, ends in place; a second step does not blink.
    let scroll = pane.subviews.compactMap { $0 as? NSScrollView }.first { !$0.isHidden }
    pane.go(sub)
    let a0 = scroll?.layer?.transform.m41 ?? 0, o0 = scroll?.layer?.opacity ?? 1
    run(50)
    pane.back()
    let o1 = scroll?.layer?.opacity ?? 1
    run(500)
    check("T29 вхід у теку: вміст заїжджає (24 пт, прозорість ≥ 0,35), швидке гортання не мигає, в кінці — на місці",
          abs(a0) > 20 && o0 >= 0.34 && o1 >= 0.34 && scroll?.layer?.transform.m41 == 0 && scroll?.layer?.opacity == 1,
          "старт зсув \(Int(a0)) пт, прозорість \(String(format: "%.2f", o0)); після другого кроку \(String(format: "%.2f", o1))")

    // 8. Hold to confirm.
    let hb = HoldButton(title: "Очистити Смітник")
    var confirmed = 0
    hb.onConfirm = { confirmed += 1 }
    hb.begin(); run(300)
    let part = hb.fraction
    hb.end(); run(500)
    let afterRelease = (hb.fraction, hb.confirmed, confirmed)
    hb.begin(); run(1100)
    let full = (hb.confirmed, confirmed)
    let hv = HoldButton(title: "VoiceOver")
    var voice = 0
    hv.onConfirm = { voice += 1 }
    let pressed = hv.accessibilityPerformPress()
    check("T29 утримання: коротке — відкочується й не підтверджує; до кінця — підтверджує; VoiceOver-натискання — одразу",
          part > 0.25 && part < 0.45 && abs(afterRelease.0) < 0.02 && !afterRelease.1 && afterRelease.2 == 0 && full.0 && full.1 == 1 && pressed && voice == 1,
          "після 0,3 с \(Int(part * 100)) %, відпустив → \(Int(afterRelease.0 * 100)) %, підтверджень \(afterRelease.2), до кінця \(full.1)")
    // Trash and «видалити назавжди» ask through the hold button (the selftest answers for it instead of a window).
    let before = HoldConfirm.asked.count
    HoldConfirm.decide = { _ in true }
    let yes = Trash.ask("Тест?", "Тест")
    HoldConfirm.decide = { _ in false }
    let no = Trash.ask("Тест?", "Тест", hold: "Очистити Смітник")
    HoldConfirm.decide = nil
    check("T29 небезпечні дії питають утриманням: підтримав — так, ні — ні (Смітник, видалити назавжди)", yes && !no && HoldConfirm.asked.count == before + 2, "")

    // «Місце на дисках» → «Видалити»: the sheet names the files, Return deletes nothing, only the named files go.
    let del = base.appendingPathComponent("T29/Видалити")
    try? fm.createDirectory(at: del.appendingPathComponent("тека.mov"), withIntermediateDirectories: true)
    for n in ["дзвінок.mp4", "лишити.mp4"] { fm.createFile(atPath: del.appendingPathComponent(n).path, contents: Data(repeating: 3, count: 4000)) }
    func item(_ n: String, dir: Bool = false) -> SpaceItem {
        SpaceItem(name: n, path: del.appendingPathComponent(n).path, is_dir: dir, size: 4000, files: 1, mtime: 0, kind: "video")
    }
    let (sheet, sheetHold) = SpaceWindow.deleteSheet([item("дзвінок.mp4")])
    let buttons = sheet.buttons.map(\.title)
    let gone = SpaceWindow.removeForever([item("дзвінок.mp4"), item("тека.mov")])
    check("T29 місце на дисках: «Видалити» — лист з назвами, «Видалити назавжди» утриманням, «У Смітник», Return нічого не робить; видаляються лише названі файли, не теки",
          buttons == ["У Смітник", "Скасувати"] && sheet.buttons.first?.keyEquivalent == "" && sheetHold.title == "Видалити назавжди"
            && sheet.informativeText.contains("дзвінок.mp4") && gone.n == 1 && gone.freed == 4000 && gone.failed.count == 1
            && !fm.fileExists(atPath: del.appendingPathComponent("дзвінок.mp4").path) && fm.fileExists(atPath: del.appendingPathComponent("лишити.mp4").path)
            && fm.fileExists(atPath: del.appendingPathComponent("тека.mov").path),
          "кнопки \(buttons), видалено \(gone.n), відмовлено \(gone.failed.count)")

    // Checkboxes carry the amber accent, not the system blue, and still behave as checkboxes.
    let cb = checkBox("Тест")
    cb.performClick(nil)
    let art = cb.alternateImage.flatMap { $0.tiffRepresentation }.flatMap { NSBitmapImageRep(data: $0) }
    let px = art?.colorAt(x: art!.pixelsWide / 8, y: art!.pixelsHigh / 2)?.usingColorSpace(.sRGB)
    check("T29 галочки: бурштинові (колір акценту), клік ставить стан як у звичайного чекбокса",
          cb.state == .on && cb.image != nil && (px?.redComponent ?? 0) > 0.85 && (px?.blueComponent ?? 1) < 0.4,
          "стан \(cb.state.rawValue), колір \(px.map { "\(Int($0.redComponent * 255)),\(Int($0.greenComponent * 255)),\(Int($0.blueComponent * 255))" } ?? "—")")

    // 9. Hover/press of toolbar buttons: a short spring (hover colour comes in, the button is pressed to 0,94).
    let hit = Hit(); hit.springy = true
    hit.frame = NSRect(x: 0, y: 0, width: 28, height: 26)
    hit.baseColor = .clear; hit.hoverColor = T.hover
    hit.mouseEntered(with: NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!)
    run(30)
    let h1 = hit.springState.hover
    run(300)
    check("T29 кнопки тулбара: hover напливає пружиною (не стрибком)", h1 > 0 && h1 < 1.2 && abs(hit.springState.hover - 1) < 0.01, "через 30 мс \(String(format: "%.2f", h1)), потім \(String(format: "%.2f", hit.springState.hover))")

    // 10. Grey rows only for a folder slower than 150 ms; a fast one never shows them.
    Motion.manual = false
    let pane2 = Pane(start: sub)
    let w3 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    w3.contentView = pane2
    pane2.load()
    let fast = pane2.skeletonShown
    setenv("RUSTLIFT_SLOW_LIST_MS", "500", 1)
    let t0 = Date()
    pane2.go(dir)
    let wait = Date().timeIntervalSince(t0)
    let slowNow = pane2.skeletonShown
    let until = Date().addingTimeInterval(3)
    while pane2.skeletonShown && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    unsetenv("RUSTLIFT_SLOW_LIST_MS")
    check("T29 скелет: швидка тека — без сірих рядків; повільна (500 мс) — сірі рядки після 150 мс, потім список",
          !fast && slowNow && wait < 0.4 && !pane2.skeletonShown && pane2.entries.count == 15,
          "швидка: \(fast ? "скелет" : "без"), повільна: чекали \(Int(wait * 1000)) мс, скелет \(slowNow ? "був" : "НЕ було"), рядків \(pane2.entries.count)")
    Motion.manual = true

    // 11. The size bar: the biggest file is the whole width, a half is a half, folders have none, off = none.
    let es = (try? Core.list(dir.path, hidden: false).entries) ?? []
    let top = es.filter { !$0.is_dir }.map(\.size).max() ?? 0
    let big = es.first { $0.size == top }!, half = es.first { $0.size == top / 2 }
    let folder = es.first { $0.is_dir }!
    let on = (Pane.share(of: big, max: top), half.flatMap { Pane.share(of: $0, max: top) }, Pane.share(of: folder, max: top))
    let speck = es.first { !$0.is_dir && $0.size == 0 || Double($0.size) < Double(top) * 0.07 }.flatMap { Pane.share(of: $0, max: top * 20) }
    Prefs.update("look") { $0.look.size_bar = false }
    let off = Pane.share(of: big, max: top)
    Prefs.update("look") { $0.look.size_bar = true }
    check("T29 смужка розміру: найбільший файл = 100 %, половина = 50 %, тека й дрібні (< 7 %) без смужки; вимкнено — немає; типово ввімкнено",
          on.0 == 1 && abs((on.1 ?? 0) - 0.5) < 0.01 && on.2 == nil && speck == nil && off == nil && Core.settingsDefaults().look.size_bar,
          "100 % → \(on.0.map { String($0) } ?? "—"), 50 % → \(on.1.map { String($0) } ?? "—"), тека → \(on.2.map { String($0) } ?? "—")")
    Motion.manual = false
}

/// `Rustlift --snapshot-hold prefix`: the real hold-to-confirm alert at several moments (empty, held, released early,
/// held to the end), drawn into PNGs without a click — nothing is deleted. Writes prefix-0.png … prefix-4.png.
func holdSnapshot(prefix: String) {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    T.reload()
    Motion.manual = true
    let (a, hb) = HoldConfirm.make(title: "Очистити Смітник?", text: "12 об'єктів буде видалено назавжди. Це не можна скасувати.",
                                   hold: "Очистити Смітник")
    a.layout()
    a.window.appearance = NSAppearance(named: .darkAqua)
    guard let v = a.window.contentView else { return }
    func shot(_ n: Int) {
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        let img = NSImage(size: v.bounds.size)
        img.lockFocus()
        T.panel.setFill(); NSRect(origin: .zero, size: v.bounds.size).fill()
        rep.draw(in: NSRect(origin: .zero, size: v.bounds.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        img.unlockFocus()
        guard let t = img.tiffRepresentation, let r = NSBitmapImageRep(data: t), let png = r.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: "\(prefix)-\(n).png"))
    }
    func run(_ s: Double) { for _ in 0..<Int(s * 60) { MotionClock.shared.advance(1.0 / 60) } }
    shot(0)
    hb.begin(); run(0.5); shot(1)
    hb.end(); run(0.1); shot(2)
    run(1)
    hb.begin(); run(0.75); shot(3)
    run(0.4); shot(4)
}

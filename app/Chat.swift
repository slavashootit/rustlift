// T23 — the search conversation: Claude (the user's subscription via the `claude` CLI, never the paid API) looks
// things up itself through Rustlift's read-only MCP tools (`rlmcp` next to the app's binary) and talks.
import AppKit

// MARK: - bridge

extension Core {
    /// A follow-up the core narrows by itself («лише відео», «без чернеток»); nil = Claude's turn.
    static func refine(_ prev: Plan, _ text: String, limit: UInt32 = 1000) -> Answer? {
        guard let json = try? String(data: JSONEncoder().encode(prev), encoding: .utf8) else { return nil }
        return try? callPublic(rl_refine(json, text, limit), Answer.self)
    }
    /// search_files arguments (JSON) → the list for the window.
    static func agentRun(_ argsJSON: String, limit: UInt32 = 1000) -> Answer? {
        try? callPublic(rl_agent_run(argsJSON, limit), Answer.self)
    }
    static func agentPrompt() -> String { (try? callPublic(rl_agent_prompt(), String.self)) ?? "" }
    static func agentFinal(_ text: String) -> AgentFinal {
        (try? callPublic(rl_agent_final(text), AgentFinal.self)) ?? AgentFinal(reply: text, show: nil, action: "", folder_name: "", suggestions: [], structured: false)
    }
}

/// Any JSON value, kept as is (Claude's `show` arguments go back to the core untouched).
struct RawJSON: Codable {
    let value: Any
    init(_ v: Any) { value = v }
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { value = NSNull() }
        else if let b = try? c.decode(Bool.self) { value = b }
        else if let i = try? c.decode(Int.self) { value = i }
        else if let n = try? c.decode(Double.self) { value = n }
        else if let s = try? c.decode(String.self) { value = s }
        else if let a = try? c.decode([RawJSON].self) { value = a.map(\.value) }
        else { value = try c.decode([String: RawJSON].self).mapValues(\.value) }
    }
    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
        try c.encode(String(data: data, encoding: .utf8) ?? "null")
    }
    var json: String? {
        guard !(value is NSNull), let d = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

struct AgentFinal: Decodable {
    let reply: String
    let show: RawJSON?
    let action: String
    let folder_name: String
    let suggestions: [String]
    let structured: Bool
}

// MARK: - conversation model

struct ChatMessage: Codable {
    /// "you" | "claude" | "rl" (an instant narrowing by the core) | "error"
    var role: String
    var text: String
    var suggestions: [String] = []
    /// «Haiku · 5,2 с» under Claude's answers.
    var meta = ""
}

struct Conversation: Codable {
    var id = UUID().uuidString
    var title = ""
    /// Claude Code session to `--resume`.
    var session: String?
    var messages: [ChatMessage] = []
    /// What the list on the right shows: search_files arguments (Claude) or a plan (instant narrowing).
    var showArgs: String?
    var plan: Plan?
    var updated = Date()
}

enum ChatStore {
    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Rustlift/chat")
    static var file: URL { dir.deletingLastPathComponent().appendingPathComponent("chats.json") }
    static let keep = 20

    static func load() -> [Conversation] {
        guard let d = try? Data(contentsOf: file) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Conversation].self, from: d)) ?? []
    }
    static func save(_ c: Conversation) {
        guard !c.messages.isEmpty else { return }
        var all = load().filter { $0.id != c.id }
        all.insert(c, at: 0)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? enc.encode(Array(all.prefix(keep))) { try? d.write(to: file, options: .atomic) }
    }
}

// MARK: - the agent

enum Agent {
    struct Turn {
        var text = ""
        var session: String?
        var lastArgs: String?
        var seconds = 0.0
        var cost = 0.0
        var error: String?
    }

    static var mcp: String? {
        let p = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("rlmcp").path
        return p.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
    }

    /// What a tool call is doing, for the status line: «шукаю: дрони вересень».
    static func status(_ name: String, _ input: [String: Any]) -> String {
        switch name.replacingOccurrences(of: "mcp__rl__", with: "") {
        case "search_files":
            var bits: [String] = []
            if let t = input["text"] as? String, !t.isEmpty { bits.append(t) }
            if let w = input["words"] as? [String], !w.isEmpty { bits.append(w.joined(separator: ", ")) }
            if let p = input["projects"] as? [String], !p.isEmpty { bits.append("#" + p.joined(separator: " #")) }
            if let d = input["disk"] as? String, !d.isEmpty { bits.append("@" + d) }
            return "шукаю: " + (bits.isEmpty ? "за фільтрами" : bits.joined(separator: " · "))
        case "list_folder":
            return "дивлюся теку: " + ((input["path"] as? String).map { ($0 as NSString).lastPathComponent } ?? "…")
        case "media_info":
            return "перевіряю відео: \((input["paths"] as? [Any])?.count ?? 0) шт."
        default: return "думаю…"
        }
    }

    /// One turn. `progress` and `done` come on the main thread.
    static func ask(_ text: String, session: String?, model: String, progress: @escaping (String) -> Void, done: @escaping (Turn) -> Void) -> Process? {
        guard let cli = Brain.cli else { done(Turn(error: "Не знайшов claude CLI")); return nil }
        guard let mcp else { done(Turn(error: "Нема rlmcp у застосунку — перезбери Rustlift")); return nil }
        let fm = FileManager.default
        try? fm.createDirectory(at: ChatStore.dir, withIntermediateDirectories: true)
        let cfg = ChatStore.dir.appendingPathComponent("mcp.json")
        let conf: [String: Any] = ["mcpServers": ["rl": ["command": mcp, "args": [String]()]]]
        try? JSONSerialization.data(withJSONObject: conf).write(to: cfg)
        let promptFile = ChatStore.dir.appendingPathComponent("system-prompt.txt")
        try? Core.agentPrompt().write(to: promptFile, atomically: true, encoding: .utf8)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.currentDirectoryURL = ChatStore.dir
        // Lean start: no hooks, skills or connectors of the user's, no built-in tools — only Rustlift's three.
        var args = ["-p", "--model", model, "--output-format", "stream-json", "--verbose",
                    "--strict-mcp-config", "--mcp-config", cfg.path, "--setting-sources", "", "--tools", "",
                    "--allowedTools", "mcp__rl__search_files,mcp__rl__list_folder,mcp__rl__media_info",
                    "--system-prompt-file", promptFile.path]
        if let session { args += ["--resume", session] }
        p.arguments = args
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = Pipe()
        let t0 = Date()
        do { try p.run() } catch { done(Turn(error: error.localizedDescription)); return nil }
        // The message goes through stdin: Process would turn Cyrillic arguments into NFD.
        input.fileHandleForWriting.write(Data(text.utf8))
        try? input.fileHandleForWriting.close()
        DispatchQueue.global(qos: .userInitiated).async {
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
            var turn = Turn()
            var buf = Data()
            func line(_ l: Data) {
                guard let o = try? JSONSerialization.jsonObject(with: l) as? [String: Any] else { return }
                if let s = o["session_id"] as? String { turn.session = s }
                switch o["type"] as? String {
                case "assistant":
                    let content = ((o["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
                    for c in content where c["type"] as? String == "tool_use" {
                        let name = c["name"] as? String ?? ""
                        let inp = c["input"] as? [String: Any] ?? [:]
                        if name.hasSuffix("search_files"), let d = try? JSONSerialization.data(withJSONObject: inp) {
                            turn.lastArgs = String(data: d, encoding: .utf8)
                        }
                        let s = status(name, inp)
                        DispatchQueue.main.async { progress(s) }
                    }
                case "result":
                    turn.text = o["result"] as? String ?? ""
                    turn.cost = o["total_cost_usd"] as? Double ?? 0
                    if o["is_error"] as? Bool == true { turn.error = turn.text.isEmpty ? "Claude не відповів" : turn.text }
                default: break
                }
            }
            let h = output.fileHandleForReading
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                buf.append(chunk)
                while let nl = buf.firstIndex(of: 10) {
                    line(buf.subdata(in: buf.startIndex..<nl))
                    buf.removeSubrange(buf.startIndex...nl)
                }
            }
            if !buf.isEmpty { line(buf) }
            p.waitUntilExit()
            killer.cancel()
            turn.seconds = Date().timeIntervalSince(t0)
            if turn.text.isEmpty && turn.error == nil {
                turn.error = p.terminationReason == .uncaughtSignal ? "Claude думав понад 2 хвилини — зупинив" : "Claude не відповів. Якщо в Терміналі `claude` просить вхід — набери там /login"
            }
            if let e = turn.error?.lowercased(), e.contains("login") || e.contains("authenticat") {
                turn.error = "термінальний Claude розлогінився. Відкрий Термінал, запусти claude і набери /login"
            }
            DispatchQueue.main.async { done(turn) }
        }
        return p
    }
}

// MARK: - the conversation column

final class ChatView: NSView {
    var onSuggestion: ((String) -> Void)?
    var onNew: (() -> Void)?
    var onHistory: ((Conversation) -> Void)?
    var currentId: (() -> String?)?

    private let scroll = NSScrollView()
    private let stack = NSStackView()
    let status = label("", T.ui(11.5), T.accent)
    private let title = label("Розмова", T.ui(11.5, .semibold), T.muted)

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let line = Fill(T.border)
        let newBtn = button("＋ Нова", "Почати нову розмову (стара лишиться в історії)") { [weak self] in self?.onNew?() }
        let histBtn = button("Історія", "Останні 20 розмов — відкрити й продовжити") { [weak self] in self?.showHistory() }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        status.lineBreakMode = .byTruncatingTail
        [title, newBtn, histBtn, scroll, status, line].forEach(addSubview)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 14), title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            newBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor), newBtn.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            histBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor), histBtn.trailingAnchor.constraint(equalTo: newBtn.leadingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 10), scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), scroll.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -6),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), status.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            status.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12), status.heightAnchor.constraint(equalToConstant: 16),
            line.topAnchor.constraint(equalTo: topAnchor, constant: 10), line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            line.trailingAnchor.constraint(equalTo: trailingAnchor), line.widthAnchor.constraint(equalToConstant: 1),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func button(_ text: String, _ tip: String, _ action: @escaping () -> Void) -> Hit {
        let h = Hit()
        h.hoverColor = T.hover
        h.radius = 5
        h.toolTip = tip
        h.onClick = action
        let l = label(text, T.ui(11.5, .medium), T.accent)
        h.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: h.leadingAnchor, constant: 7), l.trailingAnchor.constraint(equalTo: h.trailingAnchor, constant: -7),
            l.topAnchor.constraint(equalTo: h.topAnchor, constant: 3), l.bottomAnchor.constraint(equalTo: h.bottomAnchor, constant: -3),
        ])
        return h
    }

    private func showHistory() {
        let menu = NSMenu()
        let all = ChatStore.load()
        if all.isEmpty { menu.addItem(withTitle: "Розмов ще нема", action: nil, keyEquivalent: "") }
        let f = DateFormatter(); f.dateFormat = "dd.MM HH:mm"
        for c in all {
            let item = NSMenuItem(title: "\(f.string(from: c.updated))   \(c.title.prefix(60))", action: #selector(pick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = c.id
            item.state = c.id == currentId?() ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.width - 120, y: bounds.height - 30), in: self)
    }

    @objc private func pick(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let c = ChatStore.load().first(where: { $0.id == id }) else { return }
        onHistory?(c)
    }

    /// Redraws the whole conversation (it is short) and scrolls to the end.
    func render(_ c: Conversation?) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let c else { return }
        for (i, m) in c.messages.enumerated() {
            stack.addArrangedSubview(bubble(m))
            if m.role == "claude", i == c.messages.count - 1, !m.suggestions.isEmpty {
                let row = NSStackView()
                row.orientation = .vertical
                row.alignment = .leading
                row.spacing = 5
                for s in m.suggestions {
                    let b = button("→ " + s, "Надіслати «\(s)»") { [weak self] in self?.onSuggestion?(s) }
                    b.baseColor = T.accent.withAlphaComponent(0.12)
                    row.addArrangedSubview(b)
                }
                stack.addArrangedSubview(row)
            }
        }
        layoutSubtreeIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self, let doc = self.scroll.documentView else { return }
            doc.scroll(NSPoint(x: 0, y: max(0, doc.bounds.height - self.scroll.contentView.bounds.height)))
        }
    }

    private func bubble(_ m: ChatMessage) -> NSView {
        let who: String, color: NSColor
        switch m.role {
        case "you": who = "Ти"; color = T.fg
        case "claude": who = "Claude"; color = T.fg
        case "rl": who = "Rustlift · миттєво"; color = T.muted
        default: who = "Помилка"; color = T.accent
        }
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 3
        let head = label(who + (m.meta.isEmpty ? "" : "  ·  " + m.meta), T.ui(10.5, .semibold), m.role == "claude" ? T.accent : T.muted)
        let body = NSTextField(wrappingLabelWithString: m.text)
        body.font = m.role == "you" ? T.ui(13, .medium) : T.ui(13)
        body.textColor = color
        body.isSelectable = true
        body.translatesAutoresizingMaskIntoConstraints = false
        body.preferredMaxLayoutWidth = 290
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.addArrangedSubview(head)
        v.addArrangedSubview(body)
        v.translatesAutoresizingMaskIntoConstraints = false
        body.widthAnchor.constraint(lessThanOrEqualToConstant: 290).isActive = true
        return v
    }
}


// MARK: - selftest (T23): the bridge only; Claude itself is not asked.

func t23Selftest(base: URL, check: (String, Bool, String) -> Void) {
    let prev = Plan(words: ["дрон"])
    let r = Core.refine(prev, "а тепер лише відео довші за хвилину")
    check("розмова: миттєве уточнення через міст", r?.plan.kind == "video" && r?.plan.min_duration_s == 60 && r?.plan.words == ["дрон"],
          "\(r?.plan.kind ?? "—") \(r?.plan.min_duration_s ?? -1)")
    check("розмова: нове слово йде до Claude", Core.refine(prev, "а де ще такі в інших проєктах") == nil, "")
    let f = Core.agentFinal(#"{"reply":"Знайшов 2.","show":{"words":["дрон"],"kind":"video","sort":"size"},"action":"collect_copy","folder_name":"Монтаж","suggestions":["Лише 4K"]}"#)
    let args = f.show?.json ?? ""
    let a = Core.agentRun(args)
    check("розмова: відповідь Claude → список", f.structured && f.reply == "Знайшов 2." && a?.plan.kind == "video" && a?.plan.sort == "size" && f.suggestions == ["Лише 4K"],
          "\(args) → \(a?.plan.kind ?? "—")")
    let plain = Core.agentFinal("просто текст")
    check("розмова: відповідь без JSON показується як є", !plain.structured && plain.reply == "просто текст", plain.reply)
    check("розмова: промпт знає диски й правила", Core.agentPrompt().contains("search_files") && Core.agentPrompt().contains("Сьогодні"), "")
    check("розмова: rlmcp поруч із застосунком", Agent.mcp != nil || Bundle.main.bundleURL.pathExtension != "app", Agent.mcp ?? "нема")
    check("розмова: статус інструмента", Agent.status("mcp__rl__search_files", ["text": "дрони вересень", "projects": ["Альфатех"]]) == "шукаю: дрони вересень · #Альфатех", "")
    var c = Conversation(title: "тест")
    c.messages.append(ChatMessage(role: "you", text: "дрони"))
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    let back = (try? enc.encode([c])).flatMap { try? dec.decode([Conversation].self, from: $0) }
    check("розмова: історія зберігається й читається", back?.first?.messages.first?.text == "дрони", "")

    // T23.2: a column preset applies to the pane it was chosen in; the other pane keeps its own.
    let dir = base.appendingPathComponent("T23")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    Prefs.load(dir.appendingPathComponent("settings.json").path)
    let pa = Pane(start: dir), pb = Pane(start: dir)
    pa.presetName = "Звичайний"; pb.presetName = "Звичайний"
    Columns.choose("Відео", pane: pa)
    let own = Columns.preset(for: pa).name == "Відео" && Columns.preset(for: pb).name == "Звичайний"
    Columns.answer = { _, _ in "Мій T23" }
    let saved = Columns.saveAs("Мій T23", pane: pb)
    let both = saved && pb.presetName == "Мій T23" && pa.presetName == "Відео"
    Columns.remove("Мій T23")
    Columns.answer = nil
    check("колонки: пресет — лише для активної панелі", own && both && Columns.preset(for: pb).name == "Звичайний" && Columns.preset(for: pa).name == "Відео",
          "\(pa.presetName ?? "—") / \(pb.presetName ?? "—")")
}

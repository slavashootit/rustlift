// «Додатково» in Settings: optional helpers some features need (ffmpeg, rclone, Claude Code, the voice/stems engine…).
// Nothing is installed without asking: each one is a button that opens Terminal with a visible script, so the user
// sees what runs, types the password there if Homebrew asks, and can stop it. Rustlift works without any of them.
import AppKit

enum Extras {
    struct Item {
        let id: String
        let title: String
        let gives: String
        let size: String
        let installed: () -> Bool
        let script: String
        var removable = false
    }

    static let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path]
    static func has(_ tool: String) -> Bool { dirs.contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(tool)") } }

    static var stemsRoot: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/rustlift-stems") }
    static func stemsReady() -> Bool {
        ["sep", "cv"].allSatisfy { FileManager.default.isExecutableFile(atPath: stemsRoot.appendingPathComponent("\($0)/bin/python").path) }
    }

    /// Finds Homebrew, offers to install it when it is missing (the official installer), then installs `pkgs`.
    static func brew(_ pkgs: String) -> String {
        """
        BREW=$(command -v brew || ls /opt/homebrew/bin/brew /usr/local/bin/brew 2>/dev/null | head -1)
        if [ -z "$BREW" ]; then
          echo "Для цього потрібен Homebrew — безкоштовний встановлювач програм для Mac (https://brew.sh)."
          read -q "?Встановити Homebrew зараз? [y/N] " || { echo; echo "Скасовано, нічого не встановлено."; exit 0; }
          echo
          /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || exit 1
          BREW=$(ls /opt/homebrew/bin/brew /usr/local/bin/brew 2>/dev/null | head -1)
        fi
        "$BREW" install \(pkgs) || exit 1
        """
    }

    /// Finds uv (Python tool manager), installs it from astral.sh when missing.
    static let uv = """
        UV=$(command -v uv || ls "$HOME/.local/bin/uv" /opt/homebrew/bin/uv 2>/dev/null | head -1)
        if [ -z "$UV" ]; then
          echo "Ставлю uv — менеджер Python-програм (https://docs.astral.sh/uv/)…"
          curl -LsSf https://astral.sh/uv/install.sh | sh || exit 1
          UV="$HOME/.local/bin/uv"
        fi
        """

    static let items: [Item] = [
        Item(id: "ffmpeg", title: "Відео й звук (ffmpeg)",
             gives: "Тривалість, кадр, fps і кодек у списку, режим «Медіа» з прокруткою кадрів, «Перетворити» для відео й звуку, зміна швидкості.",
             size: "≈ 100 МБ", installed: { has("ffmpeg") && has("ffprobe") }, script: brew("ffmpeg")),
        Item(id: "media-tools", title: "Картинки, PDF, архіви",
             gives: "«Перетворити» для картинок (HEIC, SVG, WebP) і PDF, стиснення PDF, архіви 7z і rar, дата зйомки в перейменуванні.",
             size: "≈ 300 МБ",
             installed: { has("magick") && has("pdftoppm") && has("gs") && has("qpdf") && (has("7zz") || has("7z")) },
             script: brew("imagemagick poppler ghostscript qpdf librsvg libheif sevenzip exiftool")),
        Item(id: "rclone", title: "Google Drive (rclone)",
             gives: "«Відправити ▸ Google Drive…» з посиланням у буфері. Після встановлення увійди в «Акаунти».",
             size: "≈ 60 МБ", installed: { has("rclone") }, script: brew("rclone")),
        Item(id: "claude", title: "Розмова з Claude (Claude Code)",
             gives: "⇧↵ у пошуку — Claude шукає файли за твоїм описом. Потрібна підписка Claude. Після встановлення увімкни «Розмова з Claude» у «Фішках».",
             size: "≈ 200 МБ",
             installed: { Brain.cli != nil },
             script: """
             curl -fsSL https://claude.ai/install.sh | bash || exit 1
             echo
             echo "Тепер увійди у свій акаунт Claude: у вікні нижче напиши /login, а коли увійдеш — /exit."
             "$HOME/.local/bin/claude"
             """),
        Item(id: "transcribe", title: "Розшифровка мовлення (Parakeet)",
             gives: "«Перетворити ▸ У текст»: .txt і .srt поруч із файлом, без інтернету. Модель докачується під час першої розшифровки.",
             size: "≈ 3 ГБ разом із моделлю",
             installed: { has("parakeet-mlx") },
             script: uv + "\n\"$UV\" tool install --python 3.13 parakeet-mlx || exit 1"),
        Item(id: "stems", title: "Голос окремо, мінус, шумодав",
             gives: "«Перетворити ▸ Доріжки»: голос окремо, мінус, барабани, а також «Прибрати шум з голосу». Працює без інтернету. Моделі докачуються під час першого запуску.",
             size: "≈ 3,5 ГБ",
             installed: { stemsReady() },
             script: uv + """

             R="$HOME/.local/share/rustlift-stems"; mkdir -p "$R"
             [ -x "$R/sep/bin/python" ] || "$UV" venv --python 3.12 "$R/sep" || exit 1
             "$UV" pip install --python "$R/sep/bin/python" "audio-separator[cpu]" audioread || exit 1
             [ -x "$R/cv/bin/python" ] || "$UV" venv --python 3.12 "$R/cv" || exit 1
             "$UV" pip install --python "$R/cv/bin/python" clearvoice || exit 1
             """,
             removable: true),
    ]

    /// Writes the script as a .command file and opens it: Terminal runs it in a window the user sees.
    static func install(_ item: Item) {
        let dir = Core.support.appendingPathComponent("install")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(item.id).command")
        let text = """
        #!/bin/zsh
        clear
        echo "Rustlift: встановлюю «\(item.title)» (\(item.size))"
        echo "Закрий це вікно, щоб скасувати."
        echo
        \(item.script)
        echo
        echo "✓ Готово. Повернись у Rustlift і натисни «Перевірити ще раз»."
        rm -f "$0"
        """
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            NSWorkspace.shared.open(file)
        } catch {
            (NSApp.delegate as? AppDelegate)?.showError("Не вдалося підготувати встановлення: \(error.localizedDescription)")
        }
    }

    /// The stems engine lives outside the app; «Прибрати» moves it to the Trash (it can be put back from there).
    static func removeStems(done: @escaping () -> Void) {
        let a = NSAlert()
        a.messageText = "Прибрати рушій доріжок?"
        a.informativeText = "Тека \(stemsRoot.path) з моделями піде в Смітник. «Доріжки» й «Прибрати шум» зникнуть, поки не встановиш знову."
        a.addButton(withTitle: "Прибрати")
        a.addButton(withTitle: "Скасувати")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        NSWorkspace.shared.recycle([stemsRoot]) { _, _ in DispatchQueue.main.async(execute: done) }
    }
}

extension SettingsWindow {
    func extrasTab() -> NSView {
        func para(_ t: String, _ c: NSColor = T.muted) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: t)
            l.font = T.ui(11.5); l.textColor = c; l.preferredMaxLayoutWidth = 680
            l.translatesAutoresizingMaskIntoConstraints = false
            return l
        }
        func button(_ title: String, _ run: @escaping () -> Void) -> NSButton {
            let b = NSButton(title: title, target: nil, action: nil)
            b.bezelStyle = .rounded; b.controlSize = .small
            let t = SwitchTarget { _ in run() }
            b.target = t; b.action = #selector(SwitchTarget.fire(_:))
            objc_setAssociatedObject(b, "t", t, .OBJC_ASSOCIATION_RETAIN)
            return b
        }
        var rows: [NSView] = [
            para("Rustlift працює й без цього. Тут те, що потрібно окремим функціям. «Встановити…» відкриває Термінал зі скриптом: видно, що ставиться, і будь-коли можна закрити вікно. Без інтернету працюють усі, крім входу в Google Drive і Claude.", T.fg2),
        ]
        for item in Extras.items {
            let ok = item.installed()
            let head = NSStackView(views: [label(item.title, T.ui(13, .semibold), T.fg),
                                           label(ok ? "✓ є" : item.size, T.ui(11.5), ok ? T.ok : T.muted)])
            head.spacing = 10
            var actions: [NSView] = []
            if !ok { actions.append(button("Встановити…") { Extras.install(item) }) }
            if ok && item.removable { actions.append(button("Прибрати…") { [weak self] in Extras.removeStems { self?.rebuild() } }) }
            let line = NSStackView(views: [head] + actions); line.spacing = 14
            let block = NSStackView(views: [line, para(item.gives)])
            block.orientation = .vertical; block.alignment = .leading; block.spacing = 4
            rows.append(block)
        }
        rows.append(button("Перевірити ще раз") { [weak self] in self?.rebuild() })
        return page(rows)
    }
}

// Settings (T15): the file through the core, the features that can be switched off, and change notifications.
import AppKit

struct Shown: Codable, Equatable { var id: String; var shown: Bool }
struct LookPrefs: Codable, Equatable {
    var accent = "amber"
    var theme = "dark"        // system | dark | light
    var density = "normal"    // compact | normal | roomy
    var font: Int = 13
    var panes: Int = 2
    var motion = "system"     // system | reduce | full
    var size_bar = true       // T29: thin bar of the size share under «Розмір»
    var family = "inter"      // inter | system | fixel | rounded | serif
}
struct ColPref: Codable, Equatable { var id: String; var width: Int; var shown: Bool }
struct ColPreset: Codable, Equatable { var name: String; var cols: [ColPref] }
struct MousePrefs: Codable, Equatable {
    var back_forward = true
    var middle = "newTab"   // newTab | open | nothing
    var hwheel = "scroll"   // scroll | tabs
}
/// T18: mouse, column presets, where the shelf sits, folded sidebar sections.
struct UiPrefs: Codable, Equatable {
    var mouse = MousePrefs()
    var presets: [ColPreset] = []
    var preset = "Звичайний"
    var shelf = "right"     // right | top
    var collapsed: [String] = []
}
struct AppSettings: Codable, Equatable {
    var version = 2
    var sidebar: [Shown] = []
    var toolbar: [String] = []
    var context: [Shown] = []
    var features: [String: Bool] = [:]
    var look = LookPrefs()
    var ui = UiPrefs()
}
struct OpenedSettings: Decodable { let settings: AppSettings; let state: String; let note: String }
struct AccentDef: Decodable { let id: String; let name: String; let dark: String; let light: String }
struct PaletteDef: Decodable { let accents: [AccentDef]; let dark: [String: String]; let light: [String: String] }

extension Core {
    static let settingsFile = support.appendingPathComponent("settings.json").path
    static func settingsOpen(_ file: String) -> OpenedSettings? { try? callPublic(rl_settings_open(file), OpenedSettings.self) }
    static func settingsSave(_ s: AppSettings, file: String) -> AppSettings? { try? callPublic(rl_settings_save(file, navJSON(s)), AppSettings.self) }
    static func settingsDefaults() -> AppSettings { (try? callPublic(rl_settings_defaults(), AppSettings.self)) ?? AppSettings() }
    static func settingsPalette() -> PaletteDef? { try? callPublic(rl_settings_palette(), PaletteDef.self) }
}

/// Features that can be switched off. Off = gone from menus, buttons, sidebar, right click, the palette, and no
/// background work.
enum Feature: String, CaseIterable {
    case media, assistant, claude, space, dupes, convert, archives, pending, rename, shelf, changes, eject

    var title: String {
        switch self {
        case .media: return "Відео-колонки й прокрутка кадрів"
        case .assistant: return "ШІ-помічник у пошуку"
        case .claude: return "Розмова з Claude (⇧↵)"
        case .space: return "Місце на дисках"
        case .dupes: return "Дублікати"
        case .convert: return "Конвертація"
        case .archives: return "Архіви"
        case .pending: return "Завдання «чекає диск»"
        case .rename: return "Перейменування пачкою"
        case .shelf: return "Кошик збирання"
        case .changes: return "Що змінилось"
        case .eject: return "Безпечне виймання"
        }
    }

    var note: String {
        switch self {
        case .media: return "Тривалість, кадр, fps і кодек у списку, вид «Медіа» (⌘3) і прокрутка кадрів. Вимкнено — ffprobe не запускається."
        case .assistant: return "Пошук розуміє «відео за тиждень із зовнішнього диска». Вимкнено — шукає лише за назвою."
        case .claude: return "⇧↵ у пошуку — розмова з Claude за підпискою: сам шукає по всіх дисках, уточнює, пам'ятає розмову (T23)."
        case .space: return "Карта зайнятого місця на кожному диску (⌘⇧M) і «Винести з Мака»."
        case .dupes: return "Однакові файли на всіх дисках (⌥⌘D). Працює, лише коли відкриваєш вікно."
        case .convert: return "Правий клік → «Перетворити»: картинки, відео для Telegram, звук, PDF."
        case .archives: return "Zip/7z/rar як теки, стиснути й розпакувати, пароль у вікні."
        case .pending: return "Копіювання на відключений диск стає в чергу й докопіюється при підключенні."
        case .rename: return "Перейменування пачкою за шаблоном (⌘⇧R) і лікування назв для Windows."
        case .shelf: return "Третя вузька панель (⌘⇧B): збираєш файли з різних тек, потім копіюєш разом."
        case .changes: return "Файли, змінені сьогодні, на всіх дисках. Вимкнено — не стежить за змінами у фоні."
        case .eject: return "⏏ на касеті й ⌘E з перевіркою, хто тримає диск. Вимкнено — виймай у Finder."
        }
    }
}

enum Prefs {
    static var file = Core.settingsFile
    private(set) static var s = AppSettings()
    static var defaults = AppSettings()
    /// Posted after every change (object: the section name: "sidebar", "toolbar", "context", "features", "look").
    static let changed = Notification.Name("RustliftPrefsChanged")

    /// Reads the file; returns a note for the status bar when something was off.
    @discardableResult
    static func load(_ path: String = Core.settingsFile) -> String {
        file = path
        defaults = Core.settingsDefaults()
        guard let o = Core.settingsOpen(path) else { s = defaults; return "" }
        s = o.settings
        T.reload()
        return o.note
    }

    static func on(_ f: Feature) -> Bool { s.features[f.rawValue] ?? true }
    static func on(_ f: Feature?) -> Bool { f.map { on($0) } ?? true }

    static func update(_ section: String, _ change: (inout AppSettings) -> Void) {
        var n = s
        change(&n)
        guard n != s else { return }
        s = Core.settingsSave(n, file: file) ?? n
        if section == "look" { T.reload() }
        NotificationCenter.default.post(name: changed, object: section)
    }

    static func set(_ f: Feature, _ on: Bool) { update("features") { $0.features[f.rawValue] = on } }

    /// New order of the sidebar sections: `id` goes before (or after) the section `target`.
    static func moveSection(_ id: String, before target: String, after: Bool) {
        guard id != target else { return }
        update("sidebar") { s in
            guard let i = s.sidebar.firstIndex(where: { $0.id == id }) else { return }
            let x = s.sidebar.remove(at: i)
            let j = s.sidebar.firstIndex(where: { $0.id == target }).map { $0 + (after ? 1 : 0) } ?? s.sidebar.count
            s.sidebar.insert(x, at: j)
        }
    }

    static func shown(section id: String) -> Bool { s.sidebar.first { $0.id == id }?.shown ?? true }

    /// «Повернути як було» for one tab.
    static func reset(_ section: String) {
        update(section) { n in
            switch section {
            case "sidebar": n.sidebar = defaults.sidebar
            case "toolbar": n.toolbar = defaults.toolbar
            case "context": n.context = defaults.context
            case "features": n.features = defaults.features
            case "mouse": n.ui.mouse = defaults.ui.mouse
            default: n.look = defaults.look
            }
        }
    }
}

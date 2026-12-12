//! Settings (T15): what the sidebar, toolbar and right-click menu show, which features run, and the look.
//! One file, a schema version, migration from older shapes, and a damaged file never stops the app from starting.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const VERSION: u64 = 2;

/// Sidebar sections in their default order, and whether each shows by default (as before T15).
pub const SECTIONS: &[(&str, bool)] = &[
    ("favorites", true),
    ("projects", false),
    ("smart", true),
    ("tools", true),
    ("pending", true),
    ("shelf", false),
    ("trash", true),
    ("disks", true),
];

/// Toolbar items that can be placed, and the default set (as before T15).
pub const TOOLBAR_ALL: &[&str] = &[
    "back", "forward", "viewmode", "jump", "shelf", "search", "newfolder", "home", "space", "dupes", "changes", "eject", "panes",
    "settings", "space.fixed", "space.flexible",
];
pub const TOOLBAR_DEFAULT: &[&str] = &["back", "forward", "viewmode", "space.flexible", "jump", "shelf", "search"];

/// Right-click menu items, in order, shown by default.
pub const CONTEXT: &[(&str, bool)] = &[
    ("open", true),
    ("finder", false),
    ("copyPath", true),
    ("info", true),
    ("send", true),
    ("newFolderWith", true),
    ("copyOther", true),
    ("moveOther", true),
    ("rename", true),
    ("batchRename", true),
    ("archive", true),
    ("convert", true),
    ("shelf", true),
    ("addSidebar", true),
    ("trash", true),
];

/// Features that start switched off (T28: the Claude conversation in search is not wanted; the code stays).
pub const OFF_BY_DEFAULT: &[&str] = &["claude"];

fn feature_default(k: &str) -> bool {
    !OFF_BY_DEFAULT.contains(&k)
}

pub const FEATURES: &[&str] = &["media", "assistant", "claude", "space", "dupes", "convert", "archives", "pending", "rename", "shelf", "changes", "eject"];

pub const THEMES: &[&str] = &["system", "dark", "light"];
pub const DENSITIES: &[&str] = &["compact", "normal", "roomy"];
pub const MOTION: &[&str] = &["system", "reduce", "full"];
pub const FONT_MIN: u64 = 11;
pub const FONT_MAX: u64 = 16;

/// T18: list columns (id, default width) in the default order, and the two built-in presets.
pub const COLUMNS: &[(&str, u64)] =
    &[("name", 300), ("mtime", 112), ("kind", 48), ("size", 64), ("dur", 52), ("res", 80), ("fps", 40), ("codec", 64)];
pub const PRESET_PLAIN: &str = "Звичайний";
pub const PRESET_VIDEO: &str = "Відео";
pub const MIDDLE: &[&str] = &["newTab", "open", "nothing"];
pub const HWHEEL: &[&str] = &["scroll", "tabs"];
pub const SHELF_AT: &[&str] = &["right", "top"];
const COL_MIN: u64 = 30;
const COL_MAX: u64 = 900;

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Shown {
    pub id: String,
    pub shown: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Look {
    pub accent: String,
    pub theme: String,
    pub density: String,
    pub font: u64,
    pub panes: u64,
    pub motion: String,
    /// T29: the thin bar of a file's share of the biggest file in the folder, under its size in the list.
    #[serde(default = "yes")]
    pub size_bar: bool,
    /// Interface typeface: inter | system | fixel | rounded | serif.
    #[serde(default = "inter")]
    pub family: String,
}

fn inter() -> String {
    "inter".into()
}

fn yes() -> bool {
    true
}

impl Default for Look {
    fn default() -> Self {
        Look { accent: "amber".into(), theme: "dark".into(), density: "normal".into(), font: 13, panes: 2, motion: "system".into(), size_bar: true, family: inter() }
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Col {
    pub id: String,
    pub width: u64,
    pub shown: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ColPreset {
    pub name: String,
    pub cols: Vec<Col>,
}

/// Mouse (T18): Back/Forward side buttons, the middle button on a row, the horizontal (thumb) wheel.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(default)]
pub struct Mouse {
    pub back_forward: bool,
    pub middle: String,
    pub hwheel: String,
}

impl Default for Mouse {
    fn default() -> Self {
        Mouse { back_forward: true, middle: "newTab".into(), hwheel: "scroll".into() }
    }
}

/// T18: what the first live click asked for — mouse, column presets, where the shelf sits, folded sidebar sections.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(default)]
pub struct Ui {
    pub mouse: Mouse,
    pub presets: Vec<ColPreset>,
    pub preset: String,
    pub shelf: String,
    pub collapsed: Vec<String>,
}

fn cols(shown: &[&str], order: &[&str]) -> Vec<Col> {
    order
        .iter()
        .map(|id| Col { id: (*id).into(), width: COLUMNS.iter().find(|c| c.0 == *id).map(|c| c.1).unwrap_or(60), shown: shown.contains(id) })
        .collect()
}

pub fn default_presets() -> Vec<ColPreset> {
    vec![
        ColPreset {
            name: PRESET_PLAIN.into(),
            cols: cols(&["name", "mtime", "kind", "size"], &["name", "mtime", "kind", "size", "dur", "res", "fps", "codec"]),
        },
        ColPreset {
            name: PRESET_VIDEO.into(),
            cols: cols(&["name", "dur", "res", "fps", "size", "mtime"], &["name", "dur", "res", "fps", "size", "mtime", "kind", "codec"]),
        },
    ]
}

impl Default for Ui {
    fn default() -> Self {
        Ui { mouse: Mouse::default(), presets: default_presets(), preset: PRESET_PLAIN.into(), shelf: "right".into(), collapsed: vec![] }
    }
}

impl Ui {
    fn normalize(mut self) -> Ui {
        let d = Mouse::default();
        if !MIDDLE.contains(&self.mouse.middle.as_str()) {
            self.mouse.middle = d.middle;
        }
        if !HWHEEL.contains(&self.mouse.hwheel.as_str()) {
            self.mouse.hwheel = d.hwheel;
        }
        if !SHELF_AT.contains(&self.shelf.as_str()) {
            self.shelf = "right".into();
        }
        let mut folded: Vec<String> = Vec::new();
        for c in &self.collapsed {
            if SECTIONS.iter().any(|(k, _)| k == c) && !folded.contains(c) {
                folded.push(c.clone());
            }
        }
        self.collapsed = folded;
        // Presets: names trimmed, unique, not empty; every known column once, «Назва» always shown; the built-ins
        // come back if removed.
        let mut out: Vec<ColPreset> = Vec::new();
        for p in &self.presets {
            let name = p.name.trim().to_string();
            if name.is_empty() || out.iter().any(|o| o.name == name) {
                continue;
            }
            let mut cs: Vec<Col> = Vec::new();
            for c in &p.cols {
                if COLUMNS.iter().any(|k| k.0 == c.id) && !cs.iter().any(|o| o.id == c.id) {
                    cs.push(Col { id: c.id.clone(), width: c.width.clamp(COL_MIN, COL_MAX), shown: c.shown || c.id == "name" });
                }
            }
            for (k, w) in COLUMNS {
                if !cs.iter().any(|o| o.id == *k) {
                    cs.push(Col { id: (*k).into(), width: *w, shown: *k == "name" });
                }
            }
            out.push(ColPreset { name, cols: cs });
        }
        for b in default_presets() {
            if !out.iter().any(|o| o.name == b.name) {
                out.push(b);
            }
        }
        self.presets = out;
        if !self.presets.iter().any(|p| p.name == self.preset) {
            self.preset = PRESET_PLAIN.into();
        }
        self
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Settings {
    pub version: u64,
    pub sidebar: Vec<Shown>,
    pub toolbar: Vec<String>,
    pub context: Vec<Shown>,
    pub features: BTreeMap<String, bool>,
    pub look: Look,
    #[serde(default)]
    pub ui: Ui,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            version: VERSION,
            sidebar: SECTIONS.iter().map(|(id, s)| Shown { id: (*id).into(), shown: *s }).collect(),
            toolbar: TOOLBAR_DEFAULT.iter().map(|s| s.to_string()).collect(),
            context: CONTEXT.iter().map(|(id, s)| Shown { id: (*id).into(), shown: *s }).collect(),
            features: FEATURES.iter().map(|f| (f.to_string(), feature_default(f))).collect(),
            look: Look::default(),
            ui: Ui::default(),
        }
    }
}

/// Keeps the user's order for known ids, drops unknown ones and repeats, adds missing ones at their default place.
fn merge_shown(user: &[Shown], known: &[(&str, bool)]) -> Vec<Shown> {
    let mut out: Vec<Shown> = Vec::new();
    for u in user {
        if known.iter().any(|(k, _)| *k == u.id) && !out.iter().any(|o| o.id == u.id) {
            out.push(u.clone());
        }
    }
    for (i, (k, def)) in known.iter().enumerate() {
        if out.iter().any(|o| o.id == *k) {
            continue;
        }
        // After the nearest known item that comes before it by default.
        let at = known[..i].iter().rev().find_map(|(p, _)| out.iter().position(|o| o.id == *p)).map(|p| p + 1).unwrap_or(0);
        out.insert(at, Shown { id: (*k).into(), shown: *def });
    }
    out
}

impl Settings {
    /// Every list holds each known id once; out-of-range look values fall back to the defaults.
    pub fn normalize(mut self) -> Settings {
        let d = Look::default();
        self.version = VERSION;
        self.sidebar = merge_shown(&self.sidebar, SECTIONS);
        self.context = merge_shown(&self.context, CONTEXT);
        let mut tb: Vec<String> = Vec::new();
        for t in &self.toolbar {
            let spacer = t.starts_with("space.");
            if TOOLBAR_ALL.contains(&t.as_str()) && (spacer || !tb.contains(t)) {
                tb.push(t.clone());
            }
        }
        self.toolbar = tb;
        let mut f = BTreeMap::new();
        for k in FEATURES {
            f.insert(k.to_string(), self.features.get(*k).copied().unwrap_or(feature_default(k)));
        }
        self.features = f;
        if !ACCENTS.iter().any(|a| a.id == self.look.accent) {
            self.look.accent = d.accent;
        }
        if !THEMES.contains(&self.look.theme.as_str()) {
            self.look.theme = d.theme;
        }
        if !DENSITIES.contains(&self.look.density.as_str()) {
            self.look.density = d.density;
        }
        if !MOTION.contains(&self.look.motion.as_str()) {
            self.look.motion = d.motion;
        }
        self.look.font = self.look.font.clamp(FONT_MIN, FONT_MAX);
        if self.look.panes != 1 && self.look.panes != 2 {
            self.look.panes = 2;
        }
        self.ui = self.ui.normalize();
        self
    }

    pub fn on(&self, feature: &str) -> bool {
        self.features.get(feature).copied().unwrap_or_else(|| feature_default(feature))
    }
}

// MARK: reading any shape

fn shown_list(v: Option<&Value>) -> Vec<Shown> {
    v.and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|x| match x {
                    Value::String(s) => Some(Shown { id: s.clone(), shown: true }),
                    Value::Object(o) => Some(Shown { id: o.get("id")?.as_str()?.into(), shown: o.get("shown").and_then(|b| b.as_bool()).unwrap_or(true) }),
                    _ => None,
                })
                .collect()
        })
        .unwrap_or_default()
}

fn look_from(o: Option<&Map<String, Value>>) -> Look {
    let d = Look::default();
    let Some(o) = o else { return d };
    let s = |k: &str, def: String| o.get(k).and_then(|v| v.as_str()).map(String::from).unwrap_or(def);
    Look {
        accent: s("accent", d.accent),
        theme: s("theme", d.theme),
        density: s("density", d.density),
        font: o.get("font").and_then(|v| v.as_u64()).unwrap_or(d.font),
        panes: o.get("panes").and_then(|v| v.as_u64()).unwrap_or(d.panes),
        motion: s("motion", d.motion),
        size_bar: o.get("size_bar").and_then(|v| v.as_bool()).unwrap_or(d.size_bar),
        family: s("family", d.family),
    }
}

/// Accent given as a hex colour (version 1) → the palette entry with that colour, else the default.
fn accent_from_hex(h: &str) -> Option<String> {
    let h = h.trim().to_lowercase();
    ACCENTS.iter().find(|a| a.dark == h || a.light == h).map(|a| a.id.to_string())
}

/// Reads any known shape. Returns the settings and whether they came from an older version.
pub fn from_value(v: &Value) -> (Settings, bool) {
    let Some(o) = v.as_object() else { return (Settings::default(), false) };
    let version = o.get("version").and_then(|x| x.as_u64()).unwrap_or(1);
    let mut s = Settings::default();
    let sb = shown_list(o.get("sidebar"));
    if !sb.is_empty() {
        s.sidebar = sb;
    }
    if let Some(t) = o.get("toolbar").and_then(|t| t.as_array()) {
        s.toolbar = t.iter().filter_map(|x| x.as_str().map(String::from)).collect();
    }
    let cx = shown_list(o.get("context"));
    if !cx.is_empty() {
        s.context = cx;
    }
    if let Some(f) = o.get("features").and_then(|f| f.as_object()) {
        for (k, v) in f {
            if let Some(b) = v.as_bool() {
                s.features.insert(k.clone(), b);
            }
        }
    }
    s.look = look_from(o.get("look").and_then(|l| l.as_object()));
    if let Some(u) = o.get("ui") {
        s.ui = serde_json::from_value(u.clone()).unwrap_or_default();
    }
    if version < 2 {
        // Version 1 was flat: {"accent": "#f4b43c", "theme": "light", "hidden_sections": [...], "disabled": [...]}.
        if let Some(a) = o.get("accent").and_then(|a| a.as_str()) {
            s.look.accent = accent_from_hex(a).unwrap_or_else(|| a.to_string());
        }
        for k in ["theme", "density", "motion"] {
            if let Some(x) = o.get(k).and_then(|x| x.as_str()) {
                match k {
                    "theme" => s.look.theme = x.into(),
                    "density" => s.look.density = x.into(),
                    _ => s.look.motion = x.into(),
                }
            }
        }
        if let Some(n) = o.get("font_size").and_then(|x| x.as_u64()) {
            s.look.font = n;
        }
        s.sidebar = merge_shown(&s.sidebar, SECTIONS);
        for h in o.get("hidden_sections").and_then(|x| x.as_array()).into_iter().flatten() {
            if let Some(h) = h.as_str()
                && let Some(x) = s.sidebar.iter_mut().find(|x| x.id == h)
            {
                x.shown = false;
            }
        }
        for d in o.get("disabled").and_then(|x| x.as_array()).into_iter().flatten() {
            if let Some(d) = d.as_str() {
                s.features.insert(d.into(), false);
            }
        }
    }
    (s.normalize(), version < VERSION)
}

// MARK: file

#[derive(Serialize, Debug)]
pub struct Opened {
    pub settings: Settings,
    /// "ok" | "new" (no file yet) | "migrated" | "newer" (made by a later Rustlift, kept as is) | "broken"
    pub state: String,
    /// A sentence for the status bar, or "".
    pub note: String,
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Reads the settings. A damaged file is set aside as `settings.json.broken-<time>` and the defaults are used.
pub fn open(file: &Path) -> Opened {
    let bytes = match fs::read(file) {
        Ok(b) => b,
        Err(_) => return Opened { settings: Settings::default(), state: "new".into(), note: String::new() },
    };
    match serde_json::from_slice::<Value>(&bytes) {
        Ok(v) if v.is_object() => {
            let ver = v.get("version").and_then(|x| x.as_u64()).unwrap_or(1);
            let (s, migrated) = from_value(&v);
            if ver > VERSION {
                return Opened {
                    settings: s,
                    state: "newer".into(),
                    note: "Налаштування зроблені новішою версією Rustlift — узяв, що зрозумів; файл не чіпаю, доки нічого не зміниш".into(),
                };
            }
            if migrated {
                let _ = save(file, &s);
            }
            Opened { settings: s, state: if migrated { "migrated".into() } else { "ok".into() }, note: String::new() }
        }
        _ => {
            let aside = broken_name(file);
            let _ = fs::rename(file, &aside);
            Opened {
                settings: Settings::default(),
                state: "broken".into(),
                note: format!(
                    "Файл налаштувань пошкоджений — відклав його як «{}» і почав з типових",
                    aside.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
                ),
            }
        }
    }
}

fn broken_name(file: &Path) -> PathBuf {
    let mut n = file.as_os_str().to_owned();
    n.push(format!(".broken-{}", now()));
    PathBuf::from(n)
}

/// Normalizes and writes atomically. Returns what was written.
pub fn save(file: &Path, s: &Settings) -> io::Result<Settings> {
    let s = s.clone().normalize();
    if let Some(d) = file.parent() {
        fs::create_dir_all(d)?;
    }
    let tmp = file.with_extension("json.tmp");
    fs::write(&tmp, serde_json::to_vec_pretty(&s)?)?;
    fs::rename(&tmp, file)?;
    Ok(s)
}

// MARK: palette

pub struct Accent {
    pub id: &'static str,
    pub name: &'static str,
    /// For the dark theme (same OKLCH lightness 0.80 as the amber).
    pub dark: &'static str,
    /// For the light theme (OKLCH lightness 0.50).
    pub light: &'static str,
}

pub const ACCENTS: &[Accent] = &[
    Accent { id: "amber", name: "Бурштин", dark: "#f4b43c", light: "#835b00" },
    Accent { id: "copper", name: "Мідь", dark: "#ffa47a", light: "#994920" },
    Accent { id: "sage", name: "Шавлія", dark: "#86d489", light: "#2f7434" },
    Accent { id: "teal", name: "Бірюза", dark: "#2fd8d0", light: "#02736e" },
    Accent { id: "sky", name: "Небо", dark: "#89c3fe", light: "#2266a4" },
    Accent { id: "lilac", name: "Бузок", dark: "#c9acff", light: "#6e519d" },
    Accent { id: "rose", name: "Малина", dark: "#ff9bba", light: "#984260" },
];

/// Theme tokens by role. Dark = «Монтажна» as it was; light = warm paper in the same spirit.
pub const DARK: &[(&str, &str)] = &[
    ("bg", "#121314"), ("chrome", "#0c0d0e"), ("field", "#1c1d20"), ("hover", "#232428"), ("cassette", "#141518"),
    ("panel", "#16171a"), ("fg", "#ecebe6"), ("fg2", "#b9b7af"), ("muted", "#84827b"), ("off", "#55534e"),
    ("onAccent", "#17130a"), ("line", "#25262a"), ("lineSoft", "#1d1e21"), ("track", "#2a2b2f"), ("ok", "#7fd49a"), ("bad", "#ff8a7a"),
];
pub const LIGHT: &[(&str, &str)] = &[
    ("bg", "#f3f1ec"), ("chrome", "#e8e5de"), ("field", "#ffffff"), ("hover", "#dfdbd2"), ("cassette", "#ece9e2"),
    ("panel", "#fbfaf7"), ("fg", "#1d1c1a"), ("fg2", "#46443f"), ("muted", "#66635c"), ("off", "#9b978e"),
    ("onAccent", "#ffffff"), ("line", "#d6d2c8"), ("lineSoft", "#e2dfd7"), ("track", "#d9d5cc"), ("ok", "#2a7040"), ("bad", "#b3392b"),
];

pub fn token(theme: &[(&str, &'static str)], role: &str) -> &'static str {
    theme.iter().find(|(r, _)| *r == role).map(|(_, h)| *h).unwrap_or("#000000")
}

fn channel(c: u8) -> f64 {
    let c = c as f64 / 255.0;
    if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
}

fn luminance(hex: &str) -> f64 {
    let h = hex.trim_start_matches('#');
    let p = |i: usize| u8::from_str_radix(&h[i..i + 2], 16).unwrap_or(0);
    0.2126 * channel(p(0)) + 0.7152 * channel(p(2)) + 0.0722 * channel(p(4))
}

/// WCAG 2 contrast ratio of two hex colours.
pub fn contrast(a: &str, b: &str) -> f64 {
    let (x, y) = (luminance(a), luminance(b));
    (x.max(y) + 0.05) / (x.min(y) + 0.05)
}

pub fn palette() -> Value {
    let theme = |t: &[(&str, &str)]| -> Value { t.iter().map(|(k, v)| (k.to_string(), json!(v))).collect::<Map<String, Value>>().into() };
    json!({
        "accents": ACCENTS.iter().map(|a| json!({"id": a.id, "name": a.name, "dark": a.dark, "light": a.light})).collect::<Vec<_>>(),
        "dark": theme(DARK),
        "light": theme(LIGHT),
    })
}

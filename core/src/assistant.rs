//! The assistant's fast layer: turns a Ukrainian request into a search plan without any model.
//! "знайди всі дрони з демо 512 за вересень і склади в одну теку для монтажу" →
//! words [дрон, демо, 738], video, 2026-09-01..2026-09-30, action collect_copy, folder "Монтаж_дрон_демо_512".

use crate::index::{self, Query};
use crate::projects::{self, Project};
use serde::{Deserialize, Serialize};
use unicode_normalization::UnicodeNormalization;

#[derive(Serialize, Deserialize, Default, Clone, Debug, PartialEq)]
pub struct Plan {
    #[serde(default)]
    pub words: Vec<String>,
    /// video | photo | audio | davinci | blender | folder | ""
    #[serde(default)]
    pub kind: String,
    /// The word that set `kind` as typed («музика»): it is also searched as a name, after the files of that kind (T28).
    #[serde(default)]
    pub kind_word: String,
    /// YYYY-MM-DD or "".
    #[serde(default)]
    pub date_from: String,
    #[serde(default)]
    pub date_to: String,
    #[serde(default)]
    pub min_size_mb: f64,
    #[serde(default)]
    pub disk: String,
    /// show | collect_copy | collect_move | open
    #[serde(default)]
    pub action: String,
    #[serde(default)]
    pub folder_name: String,
    #[serde(default)]
    pub chips: Vec<(String, String)>,
    /// Projects to search in (names); several = any of them (T8).
    #[serde(default)]
    pub projects: Vec<String>,
    // T23 — the conversational search: more ways to narrow, all optional (old plans still parse).
    /// Leave out files bigger than this (0 = no limit).
    #[serde(default)]
    pub max_size_mb: f64,
    /// Words to leave out: a file goes if its name or a folder above it has one («без чернеток» → draft).
    #[serde(default)]
    pub exclude: Vec<String>,
    /// "" (best match, newest) | "size" | "newest" | "oldest" | "name" | "duration" (longest first).
    #[serde(default)]
    pub sort: String,
    /// Only inside these folders (full paths).
    #[serde(default)]
    pub under: Vec<String>,
    /// Video filters from the media cache / ffprobe (0 = none).
    #[serde(default)]
    pub min_duration_s: f64,
    #[serde(default)]
    pub max_duration_s: f64,
    /// Smallest frame height: 2160 = 4K, 1080 = Full HD.
    #[serde(default)]
    pub min_height: u32,
}

impl Plan {
    pub fn has_media_filter(&self) -> bool {
        self.min_duration_s > 0.0 || self.max_duration_s > 0.0 || self.min_height > 0 || self.sort == "duration"
    }
}

pub const VIDEO: &[&str] = &["mov", "mp4", "m4v", "mxf", "mkv", "avi", "mts", "m2ts", "webm", "mpg", "mpeg", "3gp", "braw", "r3d", "insv"];
pub const PHOTO: &[&str] = &["jpg", "jpeg", "png", "heic", "tif", "tiff", "dng", "webp", "cr2", "cr3", "arw", "nef", "raf"];
/// Render folders in the user's projects: `!RENDER` (with 1_DRAFT / 2_IN REVIEW / 3_FINAL), `_RENDERS`, `renders`.
pub const RENDER_DIRS: &[&str] = &["render", "renders", "рендер", "рендери"];
/// A bare word that is a file format: «wav», «mp4», «docx» → the extension filter (T28).
const EXT_WORDS: &[&str] = &[
    "wav", "mp3", "m4a", "flac", "aac", "aiff", "mp4", "mov", "mkv", "avi", "mxf", "braw", "mts", "docx", "doc", "xlsx", "xls", "csv", "pptx",
    "psd", "svg", "srt", "txt", "jpg", "jpeg", "png", "heic", "dng", "arw", "gif", "webp", "zip", "rar", "dmg", "apk", "blend", "drp", "prproj",
    "aep", "json", "xml", "html",
];
pub const AUDIO: &[&str] = &["wav", "mp3", "aac", "m4a", "flac", "aif", "aiff", "ogg", "opus"];

const STOP: &[&str] = &[
    "знайди", "знайти", "покажи", "показати", "шукай", "шукати", "де", "мої", "мій", "моє", "всі", "усі", "все", "усе", "весь",
    "з", "із", "зі", "за", "в", "у", "на", "і", "й", "та", "а", "що", "які", "який", "яка", "для", "мені", "будь", "ласка",
    "одну", "одна", "один", "одне", "файли", "файл", "файлів", "по", "до", "від", "про", "це", "ці", "той", "та", "ті",
    "find", "show", "all", "the", "in", "on", "from", "for", "and", "of", "files", "file", "лежить", "лежать", "є", "були",
];

const MONTHS: &[&str] = &["січ", "лют", "берез", "квіт", "трав", "черв", "лип", "серп", "верес", "жовт", "листопад", "груд"];

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Ymd(pub i32, pub u32, pub u32);

// Howard Hinnant's civil-date algorithms (days since 1970-01-01).
pub fn days_from_civil(Ymd(y, m, d): Ymd) -> i64 {
    let y = if m <= 2 { y - 1 } else { y } as i64;
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let m = m as i64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

pub fn civil_from_days(z: i64) -> Ymd {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    Ymd((if m <= 2 { y + 1 } else { y }) as i32, m, d)
}

fn days_in_month(y: i32, m: u32) -> u32 {
    let next = if m == 12 { Ymd(y + 1, 1, 1) } else { Ymd(y, m + 1, 1) };
    (days_from_civil(next) - days_from_civil(Ymd(y, m, 1))) as u32
}

fn fmt(d: Ymd) -> String {
    format!("{:04}-{:02}-{:02}", d.0, d.1, d.2)
}

fn parse_ymd(s: &str) -> Option<Ymd> {
    let mut it = s.split('-').map(|x| x.parse::<i64>().ok());
    Some(Ymd(it.next()?? as i32, it.next()?? as u32, it.next()?? as u32))
}

/// Local "today" and the UTC offset in seconds.
pub fn local_today() -> (Ymd, i64) {
    // SAFETY: localtime_r writes into the provided struct only.
    unsafe {
        let t = libc::time(std::ptr::null_mut());
        let mut tm: libc::tm = std::mem::zeroed();
        libc::localtime_r(&t, &mut tm);
        (Ymd(tm.tm_year + 1900, (tm.tm_mon + 1) as u32, tm.tm_mday as u32), tm.tm_gmtoff)
    }
}

fn stem(w: &str) -> String {
    let n = w.chars().count();
    if n < 5 || !w.chars().any(|c| ('а'..='я').contains(&c) || "іїєґ".contains(c)) {
        return w.to_string();
    }
    for end in ["ами", "ями", "ові", "еві", "ах", "ях", "ів", "їв", "ом", "ем", "ою", "ею", "і", "и", "а", "я", "у", "ю", "о", "е", "ї", "й"] {
        if let Some(s) = w.strip_suffix(end)
            && s.chars().count() >= 4
        {
            return s.to_string();
        }
    }
    w.to_string()
}

/// «15.11» → (None, 11, 15); «15.11.2026» and «2026-12-01» carry the year.
fn parse_dotted(t: &str) -> Option<(Option<i32>, u32, u32)> {
    let sep = if t.contains('.') { '.' } else if t.contains('-') { '-' } else { return None };
    let parts: Vec<&str> = t.split(sep).collect();
    if !(2..=3).contains(&parts.len()) || parts.iter().any(|p| p.is_empty() || !p.chars().all(|c| c.is_ascii_digit())) {
        return None;
    }
    let n: Vec<u32> = parts.iter().filter_map(|p| p.parse().ok()).collect();
    let (y, m, d) = match (sep, n.as_slice()) {
        ('-', [y, m, d]) if parts[0].len() == 4 => (Some(*y as i32), *m, *d),
        ('.', [d, m, y]) => (Some(if *y < 100 { 2000 + *y as i32 } else { *y as i32 }), *m, *d),
        ('.', [d, m]) => (None, *m, *d),
        _ => return None,
    };
    ((1..=12).contains(&m) && (1..=31).contains(&d) && y.is_none_or(|y| (1990..=2100).contains(&y))).then_some((y, m, d))
}

fn month_of(w: &str) -> Option<u32> {
    MONTHS.iter().position(|m| w.starts_with(m)).map(|i| i as u32 + 1)
        // "лип" is too short to be safe on its own: require a month-looking ending.
        .filter(|&m| m != 7 || ["липень", "липня", "липні"].contains(&w))
        .filter(|&m| m != 5 || ["травень", "травня", "травні"].contains(&w))
}

fn kind_of(w: &str) -> Option<&'static str> {
    let starts = |ps: &[&str]| ps.iter().any(|p| w.starts_with(p));
    if starts(&["відео", "відос", "кліп", "ролик", "футаж", "video", "movie"]) { return Some("video") }
    if starts(&["фото", "фотк", "знімк", "світлин", "photo", "картинк"]) { return Some("photo") }
    if starts(&["аудіо", "музик", "звук", "трек", "пісн", "audio", "music"]) { return Some("audio") }
    if starts(&["давінчі", "резолв", "davinci", "resolve"]) { return Some("davinci") }
    if starts(&["блендер", "blender"]) { return Some("blender") }
    if starts(&["рендер", "render"]) { return Some("renders") }
    if starts(&["документ", "доку", "docs", "document"]) { return Some("docs") }
    if ["pdf", "пдф", "pdf-ки", "пдфки", "пдфку"].contains(&w) { return Some("pdf") }
    if starts(&["таблиц", "ексел", "excel", "spreadsheet"]) { return Some("table") }
    if starts(&["презентац", "слайд", "keynote", "кейноут"]) { return Some("slides") }
    if starts(&["макет", "дизайн-макет", "psd-шк", "figma", "фігм"]) { return Some("design") }
    if ["архів", "архіви", "архівів", "архівом", "архіву", "архівах", "архівами", "archive", "archives", "зіп", "зіпи", "зіпом", "рар", "zip", "rar"].contains(&w) {
        return Some("archive");
    }
    if ["тека", "теки", "теку", "папка", "папки", "папку", "folder", "folders"].contains(&w) { return Some("folder") }
    None
}

fn disk_of(w: &str, disks: &[String]) -> Option<String> {
    let alias = if w.starts_with("кінгстон") { Some("kingston") }
        else if w.starts_with("сігейт") || w.starts_with("сігейті") { Some("seagate") }
        else if w == "ссд" || w == "ssd" { Some("ssd") }
        else if w == "мак" || w == "маку" || w.starts_with("системн") { Some("macintosh") }
        else { None };
    let needle = alias.map(str::to_string).unwrap_or_else(|| w.to_string());
    if needle.chars().count() < 3 {
        return None;
    }
    disks.iter().find(|d| d.to_lowercase().contains(&needle)).cloned()
        .or_else(|| alias.map(|a| a.to_uppercase()))
}

fn size_unit(u: &str) -> Option<f64> {
    if u.starts_with("тб") || u.starts_with("терабайт") || u == "tb" { Some(1024.0 * 1024.0) }
    else if u.starts_with("гб") || u.starts_with("гіг") || u.starts_with("гігабайт") || u == "gb" { Some(1024.0) }
    else if u.starts_with("мб") || u.starts_with("мег") || u == "mb" { Some(1.0) }
    else if u.starts_with("кб") || u == "kb" { Some(1.0 / 1024.0) }
    else { None }
}

fn split_num_unit(t: &str) -> Option<(f64, f64)> {
    let i = t.find(|c: char| !c.is_ascii_digit() && c != ',' && c != '.')?;
    let (n, u) = t.split_at(i);
    Some((n.replace(',', ".").parse().ok()?, size_unit(u)?))
}

/// Understands a request. `today` is the local date; `disks` are known catalog names.
pub fn understand(text: &str, today: Ymd, disks: &[String]) -> Plan {
    understand_p(text, today, disks, &[])
}

fn add_project(p: &mut Plan, name: &str) {
    if !p.projects.iter().any(|n| n.to_lowercase() == name.to_lowercase()) {
        p.projects.push(name.to_string());
    }
}

/// Same, knowing the projects: «#альфатех», «фінали альфатеха», «у проєкті жк обліт», «рендери для стану».
pub fn understand_p(text: &str, today: Ymd, disks: &[String], projs: &[Project]) -> Plan {
    let mut p = Plan::default();
    let mut raw: String = text.nfc().collect::<String>();
    // A quoted name is the target folder: «Монтаж 738» or "Монтаж 738".
    for (open, close) in [('«', '»'), ('"', '"'), ('“', '”')] {
        if let Some(a) = raw.find(open)
            && let Some(len) = raw[a + open.len_utf8()..].find(close)
        {
            let b = a + open.len_utf8() + len;
            p.folder_name = raw[a + open.len_utf8()..b].trim().to_string();
            raw.replace_range(a..b + close.len_utf8(), " ");
        }
    }
    let low = raw.to_lowercase();
    let toks: Vec<String> = low
        .split(|c: char| c.is_whitespace() || ",;:!?()[]".contains(c))
        .map(|t| if t.starts_with('.') { t.to_string() } else { t.trim_end_matches('.').to_string() })
        .filter(|t| !t.is_empty())
        .collect();
    let today_n = days_from_civil(today);
    let mut range: Option<(i64, i64)> = None;
    let mut purpose: Option<String> = None;
    let mut year: Option<i32> = None;
    let mut month: Option<u32> = None;
    let mut day: Option<u32> = None;
    let mut i = 0;
    while i < toks.len() {
        let t = toks[i].as_str();
        let next = toks.get(i + 1).map(|s| s.as_str()).unwrap_or("");
        let next2 = toks.get(i + 2).map(|s| s.as_str()).unwrap_or("");
        // Extension filter typed directly.
        if let Some(e) = t.strip_prefix('.').filter(|e| !e.is_empty() && e.chars().all(|c| c.is_alphanumeric())) {
            p.words.push(format!(".{e}"));
            i += 1;
            continue;
        }
        if let Some(h) = t.strip_prefix('#') {
            if !h.is_empty() {
                match projects::find_hash_in(projs, t) {
                    Some(pr) => add_project(&mut p, &pr.name),
                    None => add_project(&mut p, h),
                }
            }
            i += 1;
            continue;
        }
        // «у проєкті маркетинг», «проект альфатех»: the next words are a project's name.
        if (t.starts_with("проєкт") || t.starts_with("проект")) && !next.is_empty() {
            if let Some((pr, n)) = projects::find_in_words(projs, &toks, i + 1) {
                add_project(&mut p, &pr.name);
                i += 1 + n;
                continue;
            }
            if let Some(pr) = projects::find_hash_in(projs, next) {
                add_project(&mut p, &pr.name);
                i += 2;
                continue;
            }
        }
        if let Some(d) = t.strip_prefix('@').filter(|d| !d.is_empty()) {
            p.disk = disk_of(d, disks).unwrap_or_else(|| d.to_uppercase());
            i += 1;
            continue;
        }
        if let Some(r) = t.strip_prefix('>').and_then(split_num_unit) {
            p.min_size_mb = r.0 * r.1;
            i += 1;
            continue;
        }
        // Size: "більше 2 гіга", "понад 500мб".
        if ["більше", "понад", "більш", "від", "більший"].contains(&t) {
            if let Some((n, u)) = split_num_unit(next) {
                p.min_size_mb = n * u;
                i += 2;
                continue;
            }
            if let (Ok(n), Some(u)) = (next.replace(',', ".").parse::<f64>(), size_unit(next2)) {
                p.min_size_mb = n * u;
                i += 3;
                continue;
            }
        }
        // Dates.
        match (t, next) {
            ("сьогодні", _) => { range = Some((today_n, today_n)); i += 1; continue; }
            ("вчора", _) => { range = Some((today_n - 1, today_n - 1)); i += 1; continue; }
            ("позавчора", _) => { range = Some((today_n - 2, today_n - 2)); i += 1; continue; }
            ("торік", _) => { year = Some(today.0 - 1); i += 1; continue; }
            ("цього" | "цей" | "минулого" | "минулий" | "попереднього", w) if w.starts_with("тиж") || w.starts_with("міс") || w.starts_with("рок") || w == "рік" => {
                let last = t.starts_with("мин") || t.starts_with("поп");
                if w.starts_with("тиж") {
                    let dow = (today_n + 3).rem_euclid(7); // Monday = 0
                    let mon = today_n - dow - if last { 7 } else { 0 };
                    range = Some((mon, if last { mon + 6 } else { today_n }));
                } else if w.starts_with("міс") {
                    let (y, m) = if last { if today.1 == 1 { (today.0 - 1, 12) } else { (today.0, today.1 - 1) } } else { (today.0, today.1) };
                    let a = days_from_civil(Ymd(y, m, 1));
                    range = Some((a, if last { a + days_in_month(y, m) as i64 - 1 } else { today_n }));
                } else {
                    year = Some(if last { today.0 - 1 } else { today.0 });
                }
                i += 2;
                continue;
            }
            ("останні" | "останній" | "останнього", _) => {
                // "за останні 7 днів / 2 тижні / 3 місяці"
                let n: i64 = next.parse().unwrap_or(1);
                let unit = if next.parse::<i64>().is_ok() { next2 } else { next };
                let days = if unit.starts_with("тиж") { 7 } else if unit.starts_with("міс") { 30 } else if unit.starts_with("рок") || unit == "рік" { 365 } else if unit.starts_with("д") { 1 } else { 0 };
                if days > 0 {
                    range = Some((today_n - n * days + 1, today_n));
                    i += if next.parse::<i64>().is_ok() { 3 } else { 2 };
                    continue;
                }
                // "останні рендери": results are newest first anyway — the word is not a search term.
                i += 1;
                continue;
            }
            _ => {}
        }
        // «15.11», «15.11.2026», «2026-12-01»: one exact day.
        if let Some((y, m, d)) = parse_dotted(t) {
            let y = y.unwrap_or(if m > today.1 || (m == today.1 && d > today.2) { today.0 - 1 } else { today.0 });
            if d <= days_in_month(y, m) {
                let n = days_from_civil(Ymd(y, m, d));
                range = Some((n, n));
                i += 1;
                continue;
            }
        }
        // «1 грудня», «1 грудня 2025»: a day of a month.
        if let Ok(n) = t.parse::<u32>()
            && (1..=31).contains(&n)
            && let Some(m) = month_of(next)
        {
            day = Some(n);
            month = Some(m);
            if next2.len() == 4 && next2.chars().all(|c| c.is_ascii_digit()) && (next2.starts_with("19") || next2.starts_with("20")) {
                year = next2.parse().ok();
                i += 3;
            } else {
                i += 2;
            }
            continue;
        }
        if let Some(m) = month_of(t) {
            month = Some(m);
            i += 1;
            continue;
        }
        if t.len() == 4 && t.chars().all(|c| c.is_ascii_digit()) && (t.starts_with("19") || t.starts_with("20")) {
            year = t.parse().ok();
            i += 1;
            continue;
        }
        // Actions.
        if ["склади", "скласти", "складіть", "збери", "зібрати", "зберіть", "скопіюй", "скопіювати", "копіюй", "копіювати"].contains(&t) {
            p.action = "collect_copy".into();
            i += 1;
            continue;
        }
        if ["перенеси", "перенести", "перемісти", "перемістити", "переклади"].contains(&t) {
            p.action = "collect_move".into();
            i += 1;
            continue;
        }
        if ["відкрий", "відкрити", "відкрийте"].contains(&t) {
            p.action = "open".into();
            i += 1;
            continue;
        }
        if t == "для" && let Some((pr, n)) = projects::find_in_words(projs, &toks, i + 1) {
            add_project(&mut p, &pr.name);
            i += 1 + n;
            continue;
        }
        if t == "для" && !next.is_empty() {
            purpose = Some(stem(next));
            i += 2;
            continue;
        }
        // A bare format: «музика wav» = audio files of the wav format.
        if EXT_WORDS.contains(&t) {
            p.words.push(format!(".{t}"));
            i += 1;
            continue;
        }
        // Size and order in plain words.
        if ["великі", "великий", "велике", "великих", "великого", "важкі", "важкий", "важкі"].contains(&t) {
            p.min_size_mb = p.min_size_mb.max(100.0);
            i += 1;
            continue;
        }
        if ["найбільші", "найбільший", "найбільших", "найважчі"].contains(&t) {
            p.sort = "size".into();
            i += 1;
            continue;
        }
        if ["найновіші", "найновіший"].contains(&t) {
            p.sort = "newest".into();
            i += 1;
            continue;
        }
        if ["найстаріші", "найстаріший"].contains(&t) {
            p.sort = "oldest".into();
            i += 1;
            continue;
        }
        if let Some(k) = kind_of(t) {
            // "в одну теку" after an action is the destination, not a filter.
            let filter = !(k == "folder" && !p.action.is_empty());
            // "тека архів": a folder called «Архів», not archive files.
            if k == "archive" && p.kind == "folder" {
                p.words.push("архів".into());
            } else if k == "folder" && filter && p.kind == "archive" {
                p.kind = "folder".into();
                p.words.push("архів".into());
            } else if filter && p.kind.is_empty() {
                p.kind = k.into();
                p.kind_word = t.to_string();
            }
            i += 1;
            continue;
        }
        if let Some((pr, n)) = projects::find_in_words(projs, &toks, i) {
            add_project(&mut p, &pr.name);
            i += n;
            continue;
        }
        if let Some(d) = disk_of(t, disks) {
            p.disk = d;
            i += 1;
            continue;
        }
        // Render subfolders are named in English: 3_FINAL, 1_DRAFT.
        if let Some(e) = english_folder_word(t) {
            p.words.push(e.into());
            i += 1;
            continue;
        }
        if STOP.contains(&t) || t.chars().count() < 2 && !t.chars().all(|c| c.is_ascii_digit()) {
            i += 1;
            continue;
        }
        p.words.push(stem(t));
        i += 1;
    }
    // Month (+ year): a month later than now means last year.
    if let (Some(m), Some(d)) = (month, day) {
        let y = year.unwrap_or(if m > today.1 || (m == today.1 && d > today.2) { today.0 - 1 } else { today.0 });
        let n = days_from_civil(Ymd(y, m, d.min(days_in_month(y, m))));
        range = Some((n, n));
    } else if let Some(m) = month {
        let y = year.unwrap_or(if m > today.1 { today.0 - 1 } else { today.0 });
        let a = days_from_civil(Ymd(y, m, 1));
        range = Some((a, a + days_in_month(y, m) as i64 - 1));
    } else if let (Some(y), None) = (year, range) {
        range = Some((days_from_civil(Ymd(y, 1, 1)), days_from_civil(Ymd(y, 12, 31))));
    }
    if let Some((a, b)) = range {
        p.date_from = fmt(civil_from_days(a));
        p.date_to = fmt(civil_from_days(b));
    }
    if p.action.is_empty() {
        p.action = "show".into();
    }
    if p.action.starts_with("collect") && p.folder_name.is_empty() {
        let base = match purpose.as_deref() {
            Some(s) if s.starts_with("монтаж") => "Монтаж".to_string(),
            Some(s) => {
                let mut c = s.chars();
                c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
            }
            None => "Зібране".to_string(),
        };
        let tail: Vec<String> = p.projects.iter().map(|n| n.split_whitespace().collect::<Vec<_>>().join("_"))
            .chain(p.words.iter().filter(|w| !w.starts_with('.')).cloned())
            .collect();
        p.folder_name = if tail.is_empty() { base } else { format!("{base}_{}", tail.join("_")) };
    }
    describe(&mut p);
    p
}

/// Fills `chips` — what the assistant understood — for any plan (rule-based or from Claude).
pub fn describe(p: &mut Plan) {
    let mut c = Vec::new();
    let kind = match p.kind.as_str() {
        "video" => "відео", "photo" => "фото", "audio" => "аудіо", "davinci" => "проєкти DaVinci",
        "blender" => "проєкти Blender", "folder" => "теки", "docs" => "документи", "pdf" => "PDF",
        "table" => "таблиці", "slides" => "презентації", "design" => "макети", "archive" => "архіви",
        "renders" => "рендери (фото й відео)", _ => "",
    };
    if !kind.is_empty() {
        c.push(("Що".into(), kind.into()));
    }
    for n in &p.projects {
        c.push(("Проєкт".into(), n.clone()));
    }
    let words: Vec<&str> = p.words.iter().filter(|w| !w.starts_with('.')).map(|s| s.as_str()).collect();
    if !words.is_empty() {
        c.push(("Слова".into(), words.join(", ")));
    }
    let exts: Vec<&str> = p.words.iter().filter(|w| w.starts_with('.')).map(|s| s.as_str()).collect();
    if !exts.is_empty() {
        c.push(("Формат".into(), exts.join(" ")));
    }
    let d = |s: &str| parse_ymd(s).map(|x| format!("{:02}.{:02}.{}", x.2, x.1, x.0)).unwrap_or_default();
    match (p.date_from.is_empty(), p.date_to.is_empty()) {
        (false, false) if p.date_from == p.date_to => c.push(("Коли".into(), d(&p.date_from))),
        (false, false) => c.push(("Коли".into(), format!("{}–{}", d(&p.date_from), d(&p.date_to)))),
        (false, true) => c.push(("Коли".into(), format!("від {}", d(&p.date_from)))),
        (true, false) => c.push(("Коли".into(), format!("до {}", d(&p.date_to)))),
        _ => {}
    }
    if p.min_size_mb > 0.0 {
        let s = if p.min_size_mb >= 1024.0 { format!("від {} ГБ", trim(p.min_size_mb / 1024.0)) } else { format!("від {} МБ", trim(p.min_size_mb)) };
        c.push(("Розмір".into(), s));
    }
    if p.max_size_mb > 0.0 {
        let s = if p.max_size_mb >= 1024.0 { format!("до {} ГБ", trim(p.max_size_mb / 1024.0)) } else { format!("до {} МБ", trim(p.max_size_mb)) };
        c.push(("Розмір".into(), s));
    }
    if p.min_height > 0 {
        let s = match p.min_height { h if h >= 2160 => "4K і більше".to_string(), h if h >= 1440 => "2.7K і більше".into(), h if h >= 1080 => "Full HD і більше".into(), h => format!("від {h}p") };
        c.push(("Кадр".into(), s));
    }
    match (p.min_duration_s > 0.0, p.max_duration_s > 0.0) {
        (true, true) => c.push(("Тривалість".into(), format!("{}–{}", dur(p.min_duration_s), dur(p.max_duration_s)))),
        (true, false) => c.push(("Тривалість".into(), format!("від {}", dur(p.min_duration_s)))),
        (false, true) => c.push(("Тривалість".into(), format!("до {}", dur(p.max_duration_s)))),
        _ => {}
    }
    if !p.exclude.is_empty() {
        c.push(("Без".into(), p.exclude.join(", ")));
    }
    for u in &p.under {
        let short = u.trim_end_matches('/').rsplit('/').next().unwrap_or(u);
        c.push(("Тека".into(), short.to_string()));
    }
    let sort = match p.sort.as_str() {
        "size" => "найбільші спершу", "newest" => "найновіші спершу", "oldest" => "найстаріші спершу",
        "name" => "за назвою", "duration" => "найдовші спершу", _ => "",
    };
    if !sort.is_empty() {
        c.push(("Порядок".into(), sort.into()));
    }
    c.push(("Де".into(), if p.disk.is_empty() { "усі диски, і в шухляді теж".into() } else { p.disk.clone() }));
    match p.action.as_str() {
        "collect_copy" => c.push(("Дія".into(), format!("зібрати копією в «{}»", p.folder_name))),
        "collect_move" => c.push(("Дія".into(), format!("перенести в «{}»", p.folder_name))),
        "open" => c.push(("Дія".into(), "відкрити".into())),
        _ => {}
    }
    p.chips = c;
}

/// «фінали» → final, «чернетки» → draft: how render subfolders are named (3_FINAL, 1_DRAFT).
fn english_folder_word(w: &str) -> Option<&'static str> {
    if w.starts_with("фінал") || w.starts_with("финал") {
        Some("final")
    } else if w.starts_with("чернетк") || w.starts_with("чорнетк") || w.starts_with("чорнов") || w.starts_with("драфт") {
        Some("draft")
    } else {
        None
    }
}

/// 75 → «1:15», 30 → «30 с», 3600 → «1:00:00».
pub fn dur(s: f64) -> String {
    let t = s.round() as i64;
    if t < 60 {
        format!("{t} с")
    } else if t < 3600 {
        format!("{}:{:02}", t / 60, t % 60)
    } else {
        format!("{}:{:02}:{:02}", t / 3600, t / 60 % 60, t % 60)
    }
}

fn trim(x: f64) -> String {
    let s = format!("{x:.1}");
    s.trim_end_matches(".0").replace('.', ",")
}

/// Plan → index query. `offset` is the local UTC offset in seconds.
pub fn to_query(p: &Plan, offset: i64) -> Query {
    let mut q = Query::default();
    for w in &p.words {
        if let Some(e) = w.strip_prefix('.') {
            q.exts.push(format!(".{}", e.to_lowercase()));
        } else {
            q.add_word_with_alts(w);
        }
    }
    let exts: &[&str] = match p.kind.as_str() {
        "video" => VIDEO,
        "photo" => PHOTO,
        "audio" => AUDIO,
        "davinci" => &["drp", "drt"],
        "blender" => &["blend"],
        "docs" => &["pdf", "doc", "docx", "pages", "txt", "md", "rtf", "odt", "xlsx", "xls", "csv", "numbers", "key", "ppt", "pptx"],
        "pdf" => &["pdf"],
        "renders" => &[],
        "table" => &["xlsx", "xls", "csv", "numbers", "ods"],
        "slides" => &["key", "ppt", "pptx", "odp"],
        "design" => &["psd", "psb", "ai", "fig", "sketch", "afdesign", "afphoto", "indd", "svg"],
        "archive" => &["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "iso"],
        _ => &[],
    };
    if q.exts.is_empty() {
        q.exts = exts.iter().map(|e| format!(".{e}")).collect();
    }
    q.dirs_only = p.kind == "folder";
    if p.kind == "renders" {
        if q.exts.is_empty() {
            q.exts = VIDEO.iter().chain(PHOTO.iter()).map(|e| format!(".{e}")).collect();
        }
        q.in_dirs = RENDER_DIRS.iter().map(|s| s.to_string()).collect();
    }
    if let Some(d) = parse_ymd(&p.date_from) {
        q.date_from = days_from_civil(d) * 86400 - offset;
    }
    if let Some(d) = parse_ymd(&p.date_to) {
        q.date_to = days_from_civil(d) * 86400 + 86399 - offset;
    }
    q.min_size = (p.min_size_mb * 1024.0 * 1024.0) as u64;
    q.max_size = (p.max_size_mb * 1024.0 * 1024.0) as u64;
    for w in &p.exclude {
        q.add_exclude(english_folder_word(&w.to_lowercase()).unwrap_or(w));
    }
    q.sort = if p.sort == "duration" { String::new() } else { p.sort.clone() };
    if p.has_media_filter() && q.exts.is_empty() && !q.dirs_only {
        q.exts = VIDEO.iter().map(|e| format!(".{e}")).collect();
    }
    if !p.under.is_empty() {
        q.under = p.under.iter().map(|u| u.nfc().collect::<String>().trim_end_matches('/').to_string()).collect();
    }
    if !p.disk.is_empty() {
        q.volume = Some(p.disk.to_lowercase());
    }
    q
}

#[derive(Serialize)]
pub struct Answer {
    pub plan: Plan,
    pub results: index::Results,
}

pub fn run(plan: Plan, limit: usize) -> Answer {
    let list = if plan.projects.is_empty() { Vec::new() } else { projects::for_filter() };
    run_with(plan, limit, &list)
}

/// Runs a plan with a known project list: names become folders (Claude's «альфатех» → «Альфатех»);
/// a name no project answers to finds nothing and says so on its chip.
pub fn run_with(plan: Plan, limit: usize, list: &[Project]) -> Answer {
    let mut plan = plan;
    let (folders, resolved) = projects::folders_for(list, &plan.projects);
    let mut names: Vec<String> = Vec::new();
    for (_, r) in &resolved {
        if let Some(n) = r
            && !names.contains(n)
        {
            names.push(n.clone());
        }
    }
    let unknown: Vec<String> = resolved.iter().filter(|(_, r)| r.is_none()).map(|(n, _)| n.clone()).collect();
    // Words that only repeat a found project's name go; render folder words become English (Claude's plans too).
    let found: Vec<&Project> = list.iter().filter(|p| names.contains(&p.name)).collect();
    plan.words = plan
        .words
        .iter()
        .filter(|w| w.starts_with('.') || !found.iter().any(|p| projects::names_word(p, w)))
        // A month already in the dates is not a word of the name («листопад» from Claude).
        .filter(|w| plan.date_from.is_empty() || month_of(&w.to_lowercase()).is_none())
        .map(|w| english_folder_word(w).map(str::to_string).unwrap_or_else(|| w.clone()))
        .collect();
    let mut seen: Vec<String> = Vec::new();
    plan.words.retain(|w| if seen.contains(w) { false } else { seen.push(w.clone()); true });
    plan.projects = names.into_iter().chain(unknown.iter().cloned()).collect();
    describe(&mut plan);
    for c in plan.chips.iter_mut() {
        if c.0 == "Проєкт" && unknown.contains(&c.1) {
            c.1 = format!("{} — такого проєкту нема", c.1);
        }
    }
    let (_, offset) = local_today();
    let mut q = to_query(&plan, offset);
    if !plan.projects.is_empty() {
        let mut f = if folders.is_empty() { vec![index::NO_FOLDER.to_string()] } else { folders };
        // A folder Claude named inside a project narrows further: it wins when it lies in the project.
        if !q.under.is_empty() {
            let inner: Vec<String> = q.under.iter().filter(|u| f.iter().any(|p| u.starts_with(p.as_str()))).cloned().collect();
            if !inner.is_empty() {
                f = inner;
            }
        }
        q.under = f;
    }
    if !plan.has_media_filter() {
        let mut results = index::search_query(&q, limit);
        name_matches_after(&plan, &q, &mut results, limit, offset);
        return Answer { plan, results };
    }
    // Too many to probe all: the biggest files go first (real footage, not cut-up segments), then the
    // list is put back in the order asked for.
    let resort = q.sort.is_empty();
    if resort {
        q.sort = "size".into();
    }
    let mut results = index::search_query(&q, MEDIA_SCAN.max(limit));
    let checked = media_filter(&plan, &mut results.hits);
    if resort && plan.sort != "duration" {
        results.hits.sort_by_key(|h| std::cmp::Reverse(h.mtime));
    }
    let total_raw = results.total;
    results.total = results.hits.len();
    results.hits.truncate(limit);
    if total_raw > checked {
        plan.chips.push(("Перевірено".into(), format!("тривалість і кадр — у {checked} з {total_raw} відео")));
    }
    Answer { plan, results }
}

/// «музика wav»: after the files of the kind, the word itself is also a name — folders and files called «Музика» or «Music».
fn name_matches_after(plan: &Plan, q: &Query, results: &mut index::Results, limit: usize, offset: i64) {
    let dual = matches!(plan.kind.as_str(), "video" | "photo" | "audio" | "docs" | "table" | "slides" | "design" | "archive" | "renders");
    if !dual || plan.kind_word.is_empty() || results.hits.len() >= limit {
        return;
    }
    let mut plan2 = plan.clone();
    plan2.kind.clear();
    let word = stem(&plan.kind_word);
    plan2.kind_word.clear();
    if !plan2.words.contains(&word) {
        plan2.words.push(word);
    }
    let mut q2 = to_query(&plan2, offset);
    q2.under = q.under.clone();
    let extra = index::search_query(&q2, limit);
    let mut added = 0;
    for h in extra.hits {
        if results.hits.len() >= limit {
            break;
        }
        if !results.hits.iter().any(|x| x.path == h.path) {
            results.hits.push(h);
            added += 1;
        }
    }
    results.total += added;
}

/// How many video files a media filter looks at (ffprobe is fast, but not for 300 000 files).
pub const MEDIA_SCAN: usize = 600;

/// Keeps the hits whose duration / frame height pass; unknown ones (unplugged disk never probed) go.
/// Returns how many files were looked at.
fn media_filter(p: &Plan, hits: &mut Vec<index::Hit>) -> usize {
    hits.truncate(MEDIA_SCAN);
    let paths: Vec<std::path::PathBuf> = hits.iter().map(|h| std::path::PathBuf::from(&h.path)).collect();
    let infos = crate::media::known(&paths);
    let mut keep: Vec<(f64, index::Hit)> = Vec::new();
    for (h, info) in hits.drain(..).zip(infos) {
        let Some(m) = info else { continue };
        if (p.min_duration_s > 0.0 && m.duration < p.min_duration_s)
            || (p.max_duration_s > 0.0 && (m.duration <= 0.0 || m.duration > p.max_duration_s))
            || (p.min_height > 0 && m.width.min(m.height) < p.min_height)
        {
            continue;
        }
        keep.push((m.duration, h));
    }
    let n = paths.len();
    if p.sort == "duration" {
        keep.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    }
    *hits = keep.into_iter().map(|k| k.1).collect();
    n
}

pub fn disk_names() -> Vec<String> {
    index::status().into_iter().map(|s| s.name).filter(|n| !n.is_empty()).collect()
}

// MARK: T23 — instant follow-ups in a conversation

/// A follow-up that only narrows what is shown («а тепер лише відео», «без чернеток», «лише 4K довші за хвилину»,
/// «найбільші спершу») becomes the previous plan plus the change, without Claude. Anything with words the rule
/// layer can't place returns None and goes to Claude.
pub fn refine(prev: &Plan, text: &str, today: Ymd, disks: &[String], projs: &[Project]) -> Option<Plan> {
    let low: String = text.nfc().collect::<String>().to_lowercase();
    let low = low.replace([',', '.', '!', '?', ';', ':', '«', '»', '"'], " ");
    let mut t = format!(" {} ", low.split_whitespace().collect::<Vec<_>>().join(" "));
    let mut p = prev.clone();
    let mut changed = false;

    // «без чернеток і проксі», «крім фото» — the rest of the line is what to leave out.
    for key in [" без ", " крім ", " окрім ", " except ", " without "] {
        if let Some(i) = t.find(key) {
            let tail = t[i + key.len()..].to_string();
            t.truncate(i + 1);
            let sub = understand_p(&tail, today, disks, projs);
            let mut words: Vec<String> = sub.words.clone();
            if words.is_empty() && !sub.kind.is_empty() {
                // «без фото»: a kind to leave out — keep it simple, name its usual extensions as words.
                words = match sub.kind.as_str() { "photo" => vec![".jpg".into(), ".png".into(), ".heic".into()], _ => vec![] };
            }
            for w in words {
                let w = w.trim_start_matches('.').to_string();
                if !p.exclude.contains(&w) {
                    p.exclude.push(w);
                    changed = true;
                }
            }
            break;
        }
    }

    let re = |s: &str| regex::Regex::new(s).unwrap();
    // Duration: «довші за хвилину», «довше 30 секунд», «коротші за 2 хв», «до 15 с».
    let unit = r"(с|сек|секунд[аиу]?|хв|хвилин[аиу]?|год|годин[аиу]?)";
    let num = |m: Option<regex::Match>| m.map(|x| x.as_str().replace(',', ".").parse::<f64>().unwrap_or(1.0)).unwrap_or(1.0);
    let secs = |n: f64, u: &str| if u.starts_with("хв") { n * 60.0 } else if u.starts_with("год") { n * 3600.0 } else { n };
    let longer = re(&format!(r" (довш[іеийа]*|довгі|триваліш[іе]*|понад|більше) (за |ніж )?(\d+[.,]?\d*)? ?{unit}\b"));
    if let Some(c) = longer.captures(&t.clone()) {
        p.min_duration_s = secs(num(c.get(3)), &c[4]);
        t = t.replacen(&c[0], " ", 1);
        changed = true;
    }
    let shorter = re(&format!(r" (коротш[іеийа]*|до|менше|менш як) (за |ніж )?(\d+[.,]?\d*)? ?{unit}\b"));
    if let Some(c) = shorter.captures(&t.clone()) {
        p.max_duration_s = secs(num(c.get(3)), &c[4]);
        t = t.replacen(&c[0], " ", 1);
        changed = true;
    }
    // Size ceiling: «менше 2 гб», «до 500 мб», «менш як гіг».
    let small = re(r" (менше|менш як|до|не більше) (\d+[.,]?\d*)? ?(гб|гіг[аиі]?|gb|мб|мег[аиі]?|mb)\b");
    if let Some(c) = small.captures(&t.clone()) {
        let n = num(c.get(2));
        p.max_size_mb = if c[3].starts_with('м') || c[3].starts_with("mb") { n } else { n * 1024.0 };
        t = t.replacen(&c[0], " ", 1);
        changed = true;
    }
    // Frame: «4k», «4к», «full hd», «1080».
    for (k, h) in [(" 4k ", 2160), (" 4к ", 2160), (" uhd ", 2160), (" 2.7k ", 1440), (" full hd ", 1080), (" fullhd ", 1080), (" фулл хд ", 1080), (" 1080 ", 1080), (" 1080p ", 1080)] {
        if t.contains(k) {
            p.min_height = h;
            t = t.replacen(k, " ", 1);
            changed = true;
        }
    }
    // Order.
    for (stem, s) in [("найбільш", "size"), ("важч", "size"), ("найнов", "newest"), ("свіжіш", "newest"), ("найсвіжіш", "newest"),
        ("найстар", "oldest"), ("старіш", "oldest"), ("найдовш", "duration"), ("за назвою", "name"), ("за алфавітом", "name")] {
        if let Some(i) = t.find(stem) {
            p.sort = s.into();
            // The whole word goes (and «спершу / спочатку / першими» after it).
            let end = t[i..].find(' ').map(|j| i + j).unwrap_or(t.len());
            t.replace_range(i..end, " ");
            changed = true;
        }
    }

    // Lead-ins and fillers of a follow-up.
    const FILL: &[&str] = &["а", "тепер", "ще", "лише", "тільки", "і", "й", "та", "ну", "ок", "окей", "давай", "покажи", "залиш", "лиш",
        "спершу", "спочатку", "першими", "зверху", "з", "них", "із", "цих", "серед", "їх", "це", "ці", "все", "те", "що", "які", "only", "now", "just",
        "файли", "файлів", "першим", "мені", "будь", "ласка", "відсортуй", "сортуй", "відсортувати"];
    let rest: Vec<&str> = t.split_whitespace().filter(|w| !FILL.contains(w)).collect();
    if !rest.is_empty() {
        let sub = understand_p(&rest.join(" "), today, disks, projs);
        if !sub.words.is_empty() {
            return None; // something to look for, not just a narrowing: Claude's turn
        }
        if !sub.kind.is_empty() { p.kind = sub.kind.clone(); changed = true; }
        if !sub.date_from.is_empty() || !sub.date_to.is_empty() { p.date_from = sub.date_from.clone(); p.date_to = sub.date_to.clone(); changed = true; }
        if sub.min_size_mb > 0.0 { p.min_size_mb = sub.min_size_mb; changed = true; }
        if !sub.disk.is_empty() { p.disk = sub.disk.clone(); changed = true; }
        if !sub.projects.is_empty() { p.projects = sub.projects.clone(); changed = true; }
        if matches!(sub.action.as_str(), "collect_copy" | "collect_move" | "open") {
            p.action = sub.action.clone();
            p.folder_name = if sub.folder_name.is_empty() { prev.folder_name.clone() } else { sub.folder_name.clone() };
            changed = true;
        }
    }
    if !changed || p == *prev {
        return None;
    }
    describe(&mut p);
    Some(p)
}

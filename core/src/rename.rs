//! Batch rename (T11): a template with tokens or a simple mode → a live "було → стане" preview with conflicts,
//! then an all-or-nothing run (two steps per folder through hidden `.rlren-` names, `RENAME_EXCL`, rollback on any
//! error). Plus "Полікувати назви для Windows": NFC, forbidden characters, reserved names, too long names and paths.
//! Nothing is ever overwritten.

use crate::{media, projects};
use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use unicode_normalization::UnicodeNormalization;

#[derive(Deserialize, Clone, Debug)]
#[serde(default)]
pub struct Spec {
    /// template | replace | case | spaces | translit
    pub mode: String,
    pub template: String,
    pub start: i64,
    pub step: i64,
    /// strftime-like: %Y %y %m %d %H %M %S
    pub date_fmt: String,
    pub time_fmt: String,
    pub find: String,
    pub replace: String,
    pub regex: bool,
    pub match_case: bool,
    /// lower | upper | title | sentence
    pub case: String,
    /// remove | underscore | dash | collapse
    pub spaces: String,
    /// given (the pane's sort) | shot (date taken)
    pub order: String,
}

impl Default for Spec {
    fn default() -> Self {
        Spec {
            mode: "template".into(),
            template: "{назва}".into(),
            start: 1,
            step: 1,
            date_fmt: "%Y-%m-%d".into(),
            time_fmt: "%H-%M-%S".into(),
            find: String::new(),
            replace: String::new(),
            regex: false,
            match_case: false,
            case: "lower".into(),
            spaces: "underscore".into(),
            order: "given".into(),
        }
    }
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct Row {
    pub path: String,
    pub old: String,
    pub new: String,
    pub error: Option<String>,
}

#[derive(Serialize, Debug)]
pub struct Preview {
    pub rows: Vec<Row>,
    pub changed: usize,
    pub conflicts: usize,
}

// MARK: names

/// How APFS (and Windows) compare names: case- and normalization-insensitive.
pub fn key(name: &str) -> String {
    name.nfc().collect::<String>().to_lowercase()
}

fn split_ext(name: &str, is_dir: bool) -> (String, String) {
    if is_dir {
        return (name.to_string(), String::new());
    }
    match name.rfind('.') {
        Some(i) if i > 0 && i + 1 < name.len() => (name[..i].to_string(), name[i + 1..].to_string()),
        _ => (name.to_string(), String::new()),
    }
}

/// Why a name can't be used on macOS, or None.
pub fn name_problem(name: &str) -> Option<String> {
    if name.is_empty() {
        return Some("порожня назва".into());
    }
    if name == "." || name == ".." {
        return Some("недопустима назва".into());
    }
    if name.contains('/') {
        return Some("«/» у назві".into());
    }
    if name.contains(':') {
        return Some("«:» у назві (Finder показує його як «/»)".into());
    }
    if name.chars().any(|c| c.is_control()) {
        return Some("керівний символ у назві".into());
    }
    if name.len() > 255 {
        return Some(format!("задовга: {} байтів (можна 255)", name.len()));
    }
    None
}

// MARK: dates

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Default)]
pub struct Stamp {
    pub y: i32,
    pub mo: u32,
    pub d: u32,
    pub h: u32,
    pub mi: u32,
    pub s: u32,
}

impl Stamp {
    pub fn format(&self, f: &str) -> String {
        let mut out = String::new();
        let mut it = f.chars();
        while let Some(c) = it.next() {
            if c != '%' {
                out.push(c);
                continue;
            }
            match it.next() {
                Some('Y') => out += &format!("{:04}", self.y),
                Some('y') => out += &format!("{:02}", self.y.rem_euclid(100)),
                Some('m') => out += &format!("{:02}", self.mo),
                Some('d') => out += &format!("{:02}", self.d),
                Some('H') => out += &format!("{:02}", self.h),
                Some('M') => out += &format!("{:02}", self.mi),
                Some('S') => out += &format!("{:02}", self.s),
                Some(o) => {
                    out.push('%');
                    out.push(o);
                }
                None => out.push('%'),
            }
        }
        out
    }

    fn parse(s: &str) -> Option<Stamp> {
        // "2026-12-04 14:30:05" (exiftool -d) or "2026:12:04 14:30:05"
        let b: Vec<u32> = s.split(|c: char| !c.is_ascii_digit()).filter(|p| !p.is_empty()).filter_map(|p| p.parse().ok()).collect();
        if b.len() < 6 || b[0] < 1900 || b[1] == 0 || b[1] > 12 || b[2] == 0 || b[2] > 31 {
            return None;
        }
        Some(Stamp { y: b[0] as i32, mo: b[1], d: b[2], h: b[3], mi: b[4], s: b[5] })
    }

    fn local(secs: i64) -> Stamp {
        let t: libc::time_t = secs as libc::time_t;
        // SAFETY: `tm` is plain data; localtime_r fills it from a valid time_t.
        let mut tm: libc::tm = unsafe { std::mem::zeroed() };
        unsafe { libc::localtime_r(&t, &mut tm) };
        Stamp { y: tm.tm_year + 1900, mo: tm.tm_mon as u32 + 1, d: tm.tm_mday as u32, h: tm.tm_hour as u32, mi: tm.tm_min as u32, s: tm.tm_sec as u32 }
    }
}

const SHOT_EXT: &[&str] = &[
    "jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "insp", "webp", "avif",
    "mp4", "mov", "m4v", "mts", "m2ts", "avi", "mkv", "insv", "3gp", "mxf",
];
const VIDEO_EXT: &[&str] = &["mp4", "mov", "m4v", "mts", "m2ts", "avi", "mkv", "insv", "3gp", "mxf", "webm"];

pub fn exiftool_path() -> Option<PathBuf> {
    ["/opt/homebrew/bin/exiftool", "/usr/local/bin/exiftool"].iter().map(PathBuf::from).find(|p| p.exists())
}

/// (size, mtime) → date taken (None when the file has none).
type ShotCache = Mutex<HashMap<String, (u64, i64, Option<Stamp>)>>;

fn shot_cache() -> &'static ShotCache {
    static C: OnceLock<ShotCache> = OnceLock::new();
    C.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Date taken for photos and videos (EXIF DateTimeOriginal, QuickTime CreateDate in local time) with one exiftool
/// call for the files not cached yet; otherwise the modification date. Returns (stamp, from_shot).
pub fn dates(paths: &[PathBuf]) -> Vec<(Stamp, bool)> {
    let metas: Vec<Option<fs::Metadata>> = paths.iter().map(|p| fs::metadata(p).ok()).collect();
    let want: Vec<&PathBuf> = paths
        .iter()
        .zip(&metas)
        .filter(|(p, m)| {
            let ext = p.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
            let Some(m) = m else { return false };
            if !m.is_file() || !SHOT_EXT.contains(&ext.as_str()) {
                return false;
            }
            let c = shot_cache().lock().unwrap();
            !matches!(c.get(&*p.to_string_lossy()), Some((s, t, _)) if *s == m.len() && *t == m.mtime())
        })
        .map(|(p, _)| p)
        .collect();
    if !want.is_empty()
        && let Some(tool) = exiftool_path()
    {
        for chunk in want.chunks(500) {
            let mut cmd = Command::new(&tool);
            cmd.args(["-j", "-q", "-q", "-api", "QuickTimeUTC=1", "-d", "%Y-%m-%d %H:%M:%S", "-DateTimeOriginal", "-CreateDate", "-MediaCreateDate", "--"]);
            cmd.args(chunk.iter().map(|p| p.as_os_str()));
            let found: HashMap<String, Stamp> = cmd
                .output()
                .ok()
                .and_then(|o| serde_json::from_slice::<Vec<serde_json::Value>>(&o.stdout).ok())
                .unwrap_or_default()
                .into_iter()
                .filter_map(|v| {
                    let src = v.get("SourceFile")?.as_str()?.to_string();
                    let st = ["DateTimeOriginal", "CreateDate", "MediaCreateDate"]
                        .iter()
                        .find_map(|k| v.get(*k).and_then(|x| x.as_str()).and_then(Stamp::parse))?;
                    Some((src, st))
                })
                .collect();
            let mut c = shot_cache().lock().unwrap();
            for p in chunk {
                let k = p.to_string_lossy().into_owned();
                if let Ok(m) = fs::metadata(p) {
                    let st = found.get(&k).copied();
                    c.insert(k, (m.len(), m.mtime(), st));
                }
            }
        }
    }
    let c = shot_cache().lock().unwrap();
    paths
        .iter()
        .zip(&metas)
        .map(|(p, m)| {
            if let Some(m) = m
                && let Some((s, t, Some(st))) = c.get(&*p.to_string_lossy())
                && *s == m.len()
                && *t == m.mtime()
            {
                return (*st, true);
            }
            (Stamp::local(m.as_ref().map(|m| m.mtime()).unwrap_or(0)), false)
        })
        .collect()
}

// MARK: template

#[derive(Debug, Clone, PartialEq)]
enum Part {
    Text(String),
    Name,
    Num(usize),
    Date,
    Time,
    Ext,
    Folder,
    Project,
    Res,
    Duration,
    Unknown(String),
}

fn parse_template(t: &str) -> Vec<Part> {
    let mut out = vec![];
    let mut text = String::new();
    let mut rest = t;
    while let Some(i) = rest.find('{') {
        let Some(j) = rest[i..].find('}') else { break };
        text += &rest[..i];
        let tok = rest[i + 1..i + j].trim();
        let (name, arg) = match tok.split_once(':') {
            Some((a, b)) => (a.trim(), Some(b.trim())),
            None => (tok, None),
        };
        let part = match name.to_lowercase().as_str() {
            "назва" | "name" => Part::Name,
            "№" | "n" | "#" | "номер" => Part::Num(arg.and_then(|a| a.parse().ok()).unwrap_or(0).min(12)),
            "дата" | "date" => Part::Date,
            "час" | "time" => Part::Time,
            "розш" | "ext" => Part::Ext,
            "тека" | "folder" => Part::Folder,
            "проєкт" | "проект" | "project" => Part::Project,
            "розмір відео" | "роздільність" | "res" => Part::Res,
            "тривалість" | "duration" => Part::Duration,
            _ => Part::Unknown(tok.to_string()),
        };
        if !text.is_empty() {
            out.push(Part::Text(std::mem::take(&mut text)));
        }
        out.push(part);
        rest = &rest[i + j + 1..];
    }
    text += rest;
    if !text.is_empty() {
        out.push(Part::Text(text));
    }
    out
}

pub fn duration_text(secs: f64) -> String {
    if secs <= 0.0 {
        return String::new();
    }
    let t = secs.round() as u64;
    let (h, m, s) = (t / 3600, t / 60 % 60, t % 60);
    if h > 0 { format!("{h}h{m:02}m{s:02}s") } else { format!("{m}m{s:02}s") }
}

/// Project whose folders hold this path (the deepest folder wins).
fn project_of(list: &[projects::Project], path: &str) -> String {
    let p: String = path.nfc().collect();
    list.iter()
        .flat_map(|pr| pr.folders.iter().map(move |f| (pr, f)))
        .filter(|(_, f)| !f.is_empty() && (p == **f || p.starts_with(&format!("{f}/"))))
        .max_by_key(|(_, f)| f.len())
        .map(|(pr, _)| pr.name.clone())
        .unwrap_or_default()
}

// MARK: simple modes

/// Ukrainian → Latin, the official table of the Cabinet of Ministers resolution No. 55 of 2010-01-27.
pub fn translit(s: &str) -> String {
    let chars: Vec<char> = s.chars().collect();
    let mut out = String::new();
    let is_letter = |c: char| c.is_alphabetic() || c == '\'' || c == '’' || c == 'ʼ';
    for (i, &c) in chars.iter().enumerate() {
        let lower = c.to_lowercase().next().unwrap_or(c);
        let upper = c.is_uppercase();
        let word_start = i == 0 || !is_letter(chars[i - 1]);
        // A word written in capitals stays in capitals: «ЩУКА» → «SHCHUKA», «Щука» → «Shchuka».
        let word_caps = {
            let (mut a, mut b) = (i, i);
            while a > 0 && is_letter(chars[a - 1]) {
                a -= 1;
            }
            while b + 1 < chars.len() && is_letter(chars[b + 1]) {
                b += 1;
            }
            let letters: Vec<char> = chars[a..=b].iter().copied().filter(|c| c.is_alphabetic()).collect();
            letters.len() > 1 && letters.iter().all(|c| c.is_uppercase())
        };
        let prev_z = i > 0 && matches!(chars[i - 1].to_lowercase().next(), Some('з'));
        let t: &str = match lower {
            'а' => "a",
            'б' => "b",
            'в' => "v",
            'г' if prev_z => "gh",
            'г' => "h",
            'ґ' => "g",
            'д' => "d",
            'е' => "e",
            'є' if word_start => "ye",
            'є' => "ie",
            'ж' => "zh",
            'з' => "z",
            'и' => "y",
            'і' => "i",
            'ї' if word_start => "yi",
            'ї' => "i",
            'й' if word_start => "y",
            'й' => "i",
            'к' => "k",
            'л' => "l",
            'м' => "m",
            'н' => "n",
            'о' => "o",
            'п' => "p",
            'р' => "r",
            'с' => "s",
            'т' => "t",
            'у' => "u",
            'ф' => "f",
            'х' => "kh",
            'ц' => "ts",
            'ч' => "ch",
            'ш' => "sh",
            'щ' => "shch",
            'ь' | 'ъ' => "",
            'ю' if word_start => "yu",
            'ю' => "iu",
            'я' if word_start => "ya",
            'я' => "ia",
            // Not in the Ukrainian table, but they turn up in names.
            'ё' => "io",
            'ы' => "y",
            'э' => "e",
            '\'' | '’' | 'ʼ' if i > 0 && chars[i - 1].is_alphabetic() && i + 1 < chars.len() && chars[i + 1].is_alphabetic() => "",
            _ => {
                out.push(c);
                continue;
            }
        };
        if !upper || t.is_empty() {
            out += t;
        } else if word_caps {
            out += &t.to_uppercase();
        } else {
            let mut cs = t.chars();
            if let Some(f) = cs.next() {
                out.extend(f.to_uppercase());
                out.extend(cs);
            }
        }
    }
    out
}

fn change_case(s: &str, how: &str) -> String {
    match how {
        "upper" => s.to_uppercase(),
        "title" => {
            let mut out = String::new();
            let mut start = true;
            for c in s.chars() {
                if c.is_alphanumeric() {
                    if start { out.extend(c.to_uppercase()) } else { out.extend(c.to_lowercase()) }
                    start = false;
                } else {
                    out.push(c);
                    start = !(c == '\'' || c == '’' || c == 'ʼ');
                }
            }
            out
        }
        "sentence" => {
            let low = s.to_lowercase();
            let mut out = String::new();
            let mut done = false;
            for c in low.chars() {
                if !done && c.is_alphabetic() {
                    out.extend(c.to_uppercase());
                    done = true;
                } else {
                    out.push(c);
                }
            }
            out
        }
        _ => s.to_lowercase(),
    }
}

fn change_spaces(s: &str, how: &str) -> String {
    match how {
        "remove" => s.chars().filter(|c| !c.is_whitespace()).collect(),
        "underscore" | "dash" => {
            let to = if how == "dash" { "-" } else { "_" };
            s.split_whitespace().collect::<Vec<_>>().join(to)
        }
        _ => s.split_whitespace().collect::<Vec<_>>().join(" "),
    }
}

// MARK: preview

struct Item {
    path: PathBuf,
    name: String,
    stem: String,
    ext: String,
    folder: String,
}

fn build_regex(spec: &Spec) -> Result<Option<Regex>, String> {
    if spec.mode != "replace" || spec.find.is_empty() {
        return Ok(None);
    }
    let pat = if spec.regex { spec.find.clone() } else { regex::escape(&spec.find) };
    RegexBuilder::new(&pat).case_insensitive(!spec.match_case).build().map(Some).map_err(|e| {
        let first = e.to_string().lines().last().unwrap_or("").trim().to_string();
        format!("регулярний вираз не розібрано: {first}")
    })
}

/// "$2_$1" means groups 2 and 1 to a person; the regex crate would read "$2_" as a group named "2_".
fn group_refs(r: &str) -> String {
    let mut out = String::new();
    let cs: Vec<char> = r.chars().collect();
    let mut i = 0;
    while i < cs.len() {
        if cs[i] == '$' && i + 1 < cs.len() && cs[i + 1].is_ascii_digit() {
            let mut j = i + 1;
            while j < cs.len() && cs[j].is_ascii_digit() {
                j += 1;
            }
            out += &format!("${{{}}}", cs[i + 1..j].iter().collect::<String>());
            i = j;
        } else {
            out.push(cs[i]);
            i += 1;
        }
    }
    out
}

pub fn preview(paths: &[PathBuf], spec: &Spec) -> Result<Preview, String> {
    let re = build_regex(spec)?;
    let mut items: Vec<Item> = paths
        .iter()
        .map(|p| {
            let name = p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            let is_dir = fs::symlink_metadata(p).map(|m| m.is_dir()).unwrap_or(false);
            let (stem, ext) = split_ext(&name, is_dir);
            let folder = p.parent().and_then(|d| d.file_name()).map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            Item { path: p.clone(), name, stem, ext, folder }
        })
        .collect();
    let parts = if spec.mode == "template" { parse_template(&spec.template) } else { vec![] };
    let need_dates = spec.order == "shot" || parts.iter().any(|p| matches!(p, Part::Date | Part::Time));
    let mut stamps: Vec<Option<Stamp>> = vec![None; items.len()];
    if need_dates {
        let ps: Vec<PathBuf> = items.iter().map(|i| i.path.clone()).collect();
        stamps = dates(&ps).into_iter().map(|(s, _)| Some(s)).collect();
    }
    if spec.order == "shot" {
        let mut idx: Vec<usize> = (0..items.len()).collect();
        idx.sort_by_key(|&i| (stamps[i], i));
        let mut it: Vec<Option<Item>> = items.into_iter().map(Some).collect();
        let st = stamps.clone();
        items = idx.iter().map(|&i| it[i].take().unwrap()).collect();
        stamps = idx.iter().map(|&i| st[i]).collect();
    }
    let media_info: HashMap<String, media::MediaInfo> = if parts.iter().any(|p| matches!(p, Part::Res | Part::Duration)) {
        let vids: Vec<PathBuf> = items
            .iter()
            .filter(|i| VIDEO_EXT.contains(&i.ext.to_lowercase().as_str()))
            .map(|i| i.path.clone())
            .collect();
        media::probe_many(&vids).into_iter().map(|m| (m.path.clone(), m)).collect()
    } else {
        HashMap::new()
    };
    let projects = if parts.contains(&Part::Project) { projects::for_filter() } else { vec![] };

    let rep = if spec.regex { group_refs(&spec.replace) } else { spec.replace.replace('$', "$$") };
    let mut rows: Vec<Row> = vec![];
    for (n, it) in items.iter().enumerate() {
        let mut err: Option<String> = None;
        let new = match spec.mode.as_str() {
            "template" => {
                let mut stem = String::new();
                let mut has_ext = false;
                for p in &parts {
                    match p {
                        Part::Text(t) => stem += t,
                        Part::Name => stem += &it.stem,
                        Part::Num(pad) => {
                            let v = spec.start + spec.step * n as i64;
                            stem += &format!("{v:0pad$}", pad = *pad);
                        }
                        Part::Date => stem += &stamps[n].unwrap_or_default().format(&spec.date_fmt),
                        Part::Time => stem += &stamps[n].unwrap_or_default().format(&spec.time_fmt),
                        Part::Ext => {
                            has_ext = true;
                            stem += &it.ext;
                        }
                        Part::Folder => stem += &it.folder,
                        Part::Project => stem += &project_of(&projects, &it.path.to_string_lossy()),
                        Part::Res => {
                            if let Some(m) = media_info.get(&*it.path.to_string_lossy())
                                && m.width > 0
                            {
                                stem += &format!("{}x{}", m.width, m.height);
                            }
                        }
                        Part::Duration => {
                            if let Some(m) = media_info.get(&*it.path.to_string_lossy()) {
                                stem += &duration_text(m.duration);
                            }
                        }
                        Part::Unknown(t) => {
                            err.get_or_insert(format!("невідомий токен {{{t}}}"));
                        }
                    }
                }
                if has_ext || it.ext.is_empty() { stem } else { format!("{stem}.{}", it.ext) }
            }
            other => {
                let stem = match other {
                    "replace" => match &re {
                        Some(r) => r.replace_all(&it.stem, rep.as_str()).into_owned(),
                        None => it.stem.clone(),
                    },
                    "case" => change_case(&it.stem, &spec.case),
                    "spaces" => change_spaces(&it.stem, &spec.spaces),
                    "translit" => translit(&it.stem),
                    _ => it.stem.clone(),
                };
                if it.ext.is_empty() { stem } else { format!("{stem}.{}", it.ext) }
            }
        };
        if err.is_none() && new != it.name {
            err = name_problem(&new);
            if err.is_none() && new.starts_with('.') && !it.name.starts_with('.') {
                err = Some("назва почнеться з крапки — файл сховається".into());
            }
        }
        rows.push(Row { path: it.path.to_string_lossy().into_owned(), old: it.name.clone(), new, error: err });
    }
    mark_conflicts(&mut rows);
    let conflicts = rows.iter().filter(|r| r.error.is_some()).count();
    let changed = rows.iter().filter(|r| r.error.is_none() && r.new != r.old).count();
    Ok(Preview { rows, changed, conflicts })
}

/// Two names in the batch that end up the same, or a name taken by a file outside the batch.
fn mark_conflicts(rows: &mut [Row]) {
    let mut by_dir: HashMap<PathBuf, Vec<usize>> = HashMap::new();
    for (i, r) in rows.iter().enumerate() {
        by_dir.entry(Path::new(&r.path).parent().unwrap_or(Path::new("/")).to_path_buf()).or_default().push(i);
    }
    for (dir, idx) in by_dir {
        let moving: HashSet<String> = idx.iter().map(|&i| key(&rows[i].old)).collect();
        let others: HashMap<String, String> = fs::read_dir(&dir)
            .map(|rd| {
                rd.flatten()
                    .map(|e| e.file_name().to_string_lossy().into_owned())
                    .filter(|n| !moving.contains(&key(n)))
                    .map(|n| (key(&n), n))
                    .collect()
            })
            .unwrap_or_default();
        let mut count: HashMap<String, usize> = HashMap::new();
        for &i in &idx {
            *count.entry(key(&rows[i].new)).or_default() += 1;
        }
        for &i in &idx {
            if rows[i].error.is_some() {
                continue;
            }
            let k = key(&rows[i].new);
            if count[&k] > 1 {
                rows[i].error = Some("така сама назва ще в пачці".into());
            } else if let Some(n) = others.get(&k) {
                rows[i].error = Some(format!("зайнято: у теці вже є «{n}»"));
            }
        }
    }
}

// MARK: run

static SEQ: AtomicU64 = AtomicU64::new(0);

fn rename_excl(from: &Path, to: &Path) -> Result<(), String> {
    let (Ok(a), Ok(b)) = (CString::new(from.as_os_str().as_bytes()), CString::new(to.as_os_str().as_bytes())) else {
        return Err("недопустимий шлях".into());
    };
    // SAFETY: both are valid NUL-terminated paths for the duration of the call.
    let r = unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_EXCL) };
    if r == 0 {
        return Ok(());
    }
    let e = std::io::Error::last_os_error();
    match e.raw_os_error() {
        Some(libc::EEXIST) => Err(format!("зайнято: {}", to.display())),
        // Some file systems (exFAT, network shares) have no RENAME_EXCL: check, then a plain rename.
        Some(libc::ENOTSUP) | Some(libc::EINVAL) => {
            if fs::symlink_metadata(to).is_ok() {
                return Err(format!("зайнято: {}", to.display()));
            }
            fs::rename(from, to).map_err(|e| format!("{}: {e}", from.display()))
        }
        _ => Err(format!("{}: {e}", from.display())),
    }
}

/// Runs (from, to) pairs all-or-nothing. Consecutive pairs in one folder go in two steps (each → hidden
/// `.rlren-` name, then → final), so swaps and case-only changes work. Any error → everything done is undone.
pub fn run_pairs(pairs: &[(PathBuf, PathBuf)]) -> Result<(), String> {
    run_pairs_failing(pairs, None)
}

/// `fail_after`: tests only — pretend the n-th step failed.
#[doc(hidden)]
pub fn run_pairs_failing(pairs: &[(PathBuf, PathBuf)], fail_after: Option<usize>) -> Result<(), String> {
    let mut done: Vec<(PathBuf, PathBuf)> = vec![];
    let r = (|| {
        let mut i = 0;
        while i < pairs.len() {
            let dir = pairs[i].0.parent().map(Path::to_path_buf);
            let mut j = i;
            while j < pairs.len() && pairs[j].0.parent().map(Path::to_path_buf) == dir {
                j += 1;
            }
            let group = &pairs[i..j];
            let mut tmps = vec![];
            for (from, _) in group {
                if fail_after == Some(done.len()) {
                    return Err(format!("{}: проба збою", from.display()));
                }
                let tmp = from.with_file_name(format!(".rlren-{}-{}", std::process::id(), SEQ.fetch_add(1, Ordering::Relaxed)));
                rename_excl(from, &tmp)?;
                done.push((from.clone(), tmp.clone()));
                tmps.push(tmp);
            }
            for ((_, to), tmp) in group.iter().zip(tmps) {
                if fail_after == Some(done.len()) {
                    return Err(format!("{}: проба збою", to.display()));
                }
                rename_excl(&tmp, to)?;
                done.push((tmp, to.clone()));
            }
            i = j;
        }
        Ok(())
    })();
    if let Err(e) = r {
        let mut lost = vec![];
        for (a, b) in done.iter().rev() {
            if let Err(x) = fs::rename(b, a) {
                lost.push(format!("{} → {}: {x}", b.display(), a.display()));
            }
        }
        return Err(if lost.is_empty() {
            format!("перейменування зупинено, усе повернуто як було. Причина: {e}")
        } else {
            format!("перейменування зупинено ({e}); не вдалося повернути: {}", lost.join("; "))
        });
    }
    Ok(())
}

/// Builds the preview again and runs it. Any conflict → nothing happens. Returns the pairs for ⌘Z.
pub fn apply(paths: &[PathBuf], spec: &Spec) -> Result<Vec<(PathBuf, PathBuf)>, String> {
    let p = preview(paths, spec)?;
    if p.conflicts > 0 {
        return Err(format!("є конфлікти ({}) — нічого не перейменовано", p.conflicts));
    }
    let pairs: Vec<(PathBuf, PathBuf)> = p
        .rows
        .iter()
        .filter(|r| r.new != r.old)
        .map(|r| {
            let from = PathBuf::from(&r.path);
            let to = from.with_file_name(&r.new);
            (from, to)
        })
        .collect();
    run_pairs(&pairs)?;
    Ok(pairs)
}

// MARK: Windows

const RESERVED: &[&str] = &[
    "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4",
    "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];
const SKIP: &[&str] = &[".DS_Store", ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", "$RECYCLE.BIN", "System Volume Information", ".DocumentRevisions-V100"];
pub const MAX_NAME: usize = 255;
pub const MAX_PATH: usize = 255;

#[derive(Serialize, Clone, Debug)]
pub struct Issue {
    pub path: String,
    pub old: String,
    pub new: String,
    pub problems: Vec<String>,
    /// Something that renaming this item can't fix (a path too long because of the folders above).
    pub warn: Option<String>,
    pub depth: usize,
}

#[derive(Serialize, Debug)]
pub struct WinScan {
    pub issues: Vec<Issue>,
    pub scanned: usize,
    pub problems: usize,
}

fn u16len(s: &str) -> usize {
    s.encode_utf16().count()
}

fn skip(name: &str) -> bool {
    SKIP.contains(&name) || name.starts_with("._") || name.starts_with(".rlren-")
}

/// The fixed name and what was wrong (empty when the name is fine).
pub fn win_name(name: &str, is_dir: bool) -> (String, Vec<String>) {
    let mut probs = vec![];
    let mut n: String = name.nfc().collect();
    if n != name {
        probs.push("NFD: літери «й», «ї» розкладені (macOS)".to_string());
    }
    let mut shown: Vec<char> = n.chars().filter(|c| "\\/:*?\"<>|".contains(*c) || c.is_control()).map(|c| if c.is_control() { '␀' } else { c }).collect();
    if !shown.is_empty() {
        shown.sort();
        shown.dedup();
        probs.push(format!("заборонені символи {}", shown.iter().map(|c| format!("«{c}»")).collect::<Vec<_>>().join(" ")));
        n = n.chars().map(|c| if "\\/:*?\"<>|".contains(c) || c.is_control() { '_' } else { c }).collect();
    }
    let trimmed = n.trim_end_matches(['.', ' ']).to_string();
    if trimmed != n {
        probs.push("крапка чи пробіл у кінці".to_string());
        n = if trimmed.is_empty() { "_".into() } else { trimmed };
    }
    let base = n.split('.').next().unwrap_or("").trim_end().to_uppercase();
    if RESERVED.contains(&base.as_str()) {
        probs.push(format!("зарезервована назва {base}"));
        let at = n.find('.').unwrap_or(n.len());
        n.insert(at, '_');
    }
    if u16len(&n) > MAX_NAME {
        probs.push(format!("назва довша за {MAX_NAME} ({})", u16len(&n)));
        n = shorten(&n, is_dir, MAX_NAME);
    }
    (n, probs)
}

/// Cuts the stem so the name fits in `max` UTF-16 units, keeping the extension.
fn shorten(name: &str, is_dir: bool, max: usize) -> String {
    let (stem, ext) = split_ext(name, is_dir);
    let tail = if ext.is_empty() { String::new() } else { format!(".{ext}") };
    let room = max.saturating_sub(u16len(&tail)).max(1);
    let mut s = String::new();
    for c in stem.chars() {
        if u16len(&s) + c.len_utf16() > room {
            break;
        }
        s.push(c);
    }
    let s = s.trim_end_matches(['.', ' ']).to_string();
    format!("{}{tail}", if s.is_empty() { "_" } else { &s })
}

fn with_number(name: &str, is_dir: bool, n: usize) -> String {
    let (stem, ext) = split_ext(name, is_dir);
    if ext.is_empty() { format!("{stem} ({n})") } else { format!("{stem} ({n}).{ext}") }
}

/// Where Windows paths start counting: the disk for `/Volumes/X/…`, otherwise the folder holding the selection.
fn win_base(p: &Path) -> PathBuf {
    let c: Vec<_> = p.components().collect();
    if c.len() > 3 && c[1].as_os_str() == "Volumes" {
        return c[..3].iter().collect();
    }
    p.parent().unwrap_or(Path::new("/")).to_path_buf()
}

/// Looks at the given items and everything inside them (not following links) for names Windows won't take.
pub fn win_scan(roots: &[PathBuf]) -> WinScan {
    let mut out = WinScan { issues: vec![], scanned: 0, problems: 0 };
    let mut by_dir: Vec<(PathBuf, Vec<PathBuf>)> = vec![];
    for r in roots {
        let d = r.parent().unwrap_or(Path::new("/")).to_path_buf();
        match by_dir.iter_mut().find(|(x, _)| *x == d) {
            Some((_, v)) => v.push(r.clone()),
            None => by_dir.push((d, vec![r.clone()])),
        }
    }
    for (dir, items) in by_dir {
        let base = win_base(&items[0]);
        let rel = dir.strip_prefix(&base).map(|r| r.to_string_lossy().into_owned()).unwrap_or_default();
        let siblings: Vec<String> = fs::read_dir(&dir).map(|rd| rd.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect()).unwrap_or_default();
        check_group(&dir, &rel, &items, &siblings, 0, &mut out);
    }
    out.problems = out.issues.iter().map(|i| i.problems.len()).sum();
    out
}

/// One folder's worth of items (`items` ⊆ `siblings`); then down into folders with their new relative path.
fn check_group(dir: &Path, rel: &str, items: &[PathBuf], siblings: &[String], depth: usize, out: &mut WinScan) {
    let names: Vec<(PathBuf, String, bool)> = items
        .iter()
        .filter_map(|p| {
            let n = p.file_name()?.to_string_lossy().into_owned();
            if skip(&n) {
                return None;
            }
            let is_dir = fs::symlink_metadata(p).map(|m| m.is_dir()).unwrap_or(false);
            Some((p.clone(), n, is_dir))
        })
        .collect();
    let fixed: Vec<(String, Vec<String>)> = names.iter().map(|(_, n, d)| win_name(n, *d)).collect();
    // Names that stay: siblings outside the batch, and batch items that need no change.
    let changing: HashSet<String> = names.iter().zip(&fixed).filter(|((_, n, _), (f, _))| f != n).map(|((_, n, _), _)| n.clone()).collect();
    let mut taken: HashSet<String> = siblings.iter().filter(|s| !changing.contains(*s)).map(|s| key(s)).collect();
    for ((p, n, is_dir), (f, probs)) in names.iter().zip(fixed) {
        out.scanned += 1;
        let mut probs = probs;
        let mut new = f;
        if new != *n {
            if taken.contains(&key(&new)) {
                let mut k = 2;
                while taken.contains(&key(&with_number(&new, *is_dir, k))) {
                    k += 1;
                }
                probs.push(format!("«{new}» уже є поруч → ({k})"));
                new = with_number(&new, *is_dir, k);
            }
            taken.insert(key(&new));
        }
        let mut warn = None;
        let full = |name: &str| if rel.is_empty() { name.to_string() } else { format!("{rel}/{name}") };
        let len = u16len(&full(&new));
        if len > MAX_PATH {
            // Room left for this name after the folders above; the stem keeps at least 40 characters.
            let room = MAX_PATH.saturating_sub(len - u16len(&new));
            let (_, ext) = split_ext(&new, *is_dir);
            let min = 40 + if ext.is_empty() { 0 } else { 1 + u16len(&ext) };
            let shorter = shorten(&new, *is_dir, room);
            if !*is_dir && room >= min && !taken.contains(&key(&shorter)) {
                probs.push(format!("шлях довший за {MAX_PATH} ({len})"));
                taken.remove(&key(&new));
                taken.insert(key(&shorter));
                new = shorter;
            } else {
                warn = Some(format!("шлях {len} знаків (Windows бере {MAX_PATH}) — скороти назви тек вище"));
            }
        }
        if new != *n || warn.is_some() {
            out.issues.push(Issue { path: p.to_string_lossy().into_owned(), old: n.clone(), new: new.clone(), problems: probs, warn, depth });
        }
        if *is_dir && !fs::symlink_metadata(p).map(|m| m.file_type().is_symlink()).unwrap_or(true) {
            let kids: Vec<String> = fs::read_dir(p).map(|rd| rd.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect()).unwrap_or_default();
            let paths: Vec<PathBuf> = kids.iter().map(|k| p.join(k)).collect();
            check_group(p, &full(&new), &paths, &kids, depth + 1, out);
        }
    }
    let _ = dir;
}

/// The fixes as ready pairs: the deepest folders first, one folder after another (so a folder is renamed only
/// after everything inside it).
pub fn win_plan(roots: &[PathBuf]) -> Vec<(PathBuf, PathBuf)> {
    let scan = win_scan(roots);
    let mut fixes: Vec<&Issue> = scan.issues.iter().filter(|i| i.new != i.old).collect();
    fixes.sort_by(|a, b| b.depth.cmp(&a.depth).then_with(|| Path::new(&a.path).parent().cmp(&Path::new(&b.path).parent())));
    fixes
        .iter()
        .map(|i| {
            let from = PathBuf::from(&i.path);
            let to = from.with_file_name(&i.new);
            (from, to)
        })
        .collect()
}

/// Scans again and fixes all-or-nothing. Returns the pairs for ⌘Z (in the order they ran).
pub fn win_apply(roots: &[PathBuf]) -> Result<Vec<(PathBuf, PathBuf)>, String> {
    let pairs = win_plan(roots);
    run_pairs(&pairs)?;
    Ok(pairs)
}

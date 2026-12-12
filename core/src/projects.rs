//! Projects (a text folder on the Mac + media folders on other disks, with saved tabs) and smart folders
//! (saved searches). Discovery reads each project's CLAUDE.md and checks the media paths against the disk
//! catalogs, so it works while the media disk is unplugged.

use crate::index::{self, Catalog};
use crate::space;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::Arc;
use unicode_normalization::UnicodeNormalization;

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct Project {
    pub id: String,
    pub name: String,
    /// The text folder first, then media folders.
    pub folders: Vec<String>,
    /// Saved tabs of the left and right panes for this project's workspace.
    #[serde(default)]
    pub left: Vec<String>,
    #[serde(default)]
    pub right: Vec<String>,
    #[serde(default)]
    pub pinned: bool,
    /// Discovery notes: "тека переїхала …", "теку не знайдено …".
    #[serde(default)]
    pub notes: Vec<String>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct Smart {
    pub id: String,
    pub name: String,
    pub query: String,
    /// A plan made by Claude, saved so it reruns without asking again.
    #[serde(default)]
    pub plan: Option<serde_json::Value>,
}

/// A folder in the sidebar's «Улюблені» (the user's own list; first filled from ForkLift).
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct Fav {
    #[serde(default)]
    pub name: String,
    pub path: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct Registry {
    /// None until the app fills it once (from ForkLift's favourites, or the usual home folders).
    #[serde(default)]
    pub favorites: Option<Vec<Fav>>,
    #[serde(default)]
    pub projects: Vec<Project>,
    #[serde(default)]
    pub smart: Vec<Smart>,
    /// Names the user removed: discovery never brings them back.
    #[serde(default)]
    pub dismissed: Vec<String>,
}

fn nfc(s: &str) -> String {
    s.nfc().collect()
}

pub fn default_smart() -> Vec<Smart> {
    // the user (2026-12-04): the one smart folder he would use — the newest renders of every project,
    // drafts and finals alike, photos and videos.
    [("Останні рендери", "рендери")]
    .iter()
    .enumerate()
    .map(|(i, (n, q))| Smart { id: format!("default-{i}"), name: n.to_string(), query: q.to_string(), plan: None })
    .collect()
}

// MARK: reading CLAUDE.md

/// Media project folders named in a text, most mentioned first: `/Volumes/<disk>/PROJECTS/<Client>`
/// or `/Volumes/<disk>/PROJECTS/BRAVO/<project>` (BRAVO is an umbrella folder).
pub fn media_paths(text: &str) -> Vec<String> {
    let text = nfc(text);
    let mut counts: Vec<(String, usize)> = Vec::new();
    let mut rest = text.as_str();
    while let Some(at) = rest.find("/Volumes/") {
        let tail = &rest[at..];
        let end = tail.find(['`', '"', '»', ')', '\n', '*', '|', ']', '\'']).unwrap_or(tail.len());
        let raw = tail[..end].trim_end_matches([' ', '.', ',', ':', ';', '/']);
        rest = &tail["/Volumes/".len()..];
        let parts: Vec<&str> = raw.split('/').filter(|s| !s.is_empty()).collect();
        // ["Volumes", disk, "PROJECTS", client, (project)]
        if parts.len() < 4 || parts[2] != "PROJECTS" {
            continue;
        }
        let take = if parts[3] == "BRAVO" { 5 } else { 4 };
        if parts.len() < take {
            continue;
        }
        let comps = &parts[..take];
        if comps.iter().any(|c| c.contains('<') || c.contains('>') || c.starts_with("Шаблон")) || comps[take - 1].starts_with('!') {
            continue;
        }
        let p = format!("/{}", comps.join("/"));
        match counts.iter_mut().find(|(q, _)| *q == p) {
            Some(c) => c.1 += 1,
            None => counts.push((p, 1)),
        }
    }
    counts.sort_by_key(|a| std::cmp::Reverse(a.1)); // stable: ties keep first-mention order
    counts.into_iter().map(|(p, _)| p).collect()
}

// MARK: checking paths against catalogs

#[derive(Debug, PartialEq)]
pub enum Found {
    Exact(String),
    Moved(String),
    Missing,
    /// No catalog covers this path: keep it as written.
    Unknown,
}

fn catalog_for(cats: &[Arc<Catalog>], path: &str) -> Option<Arc<Catalog>> {
    cats.iter()
        .filter(|c| {
            let a = c.space();
            a.roots.iter().any(|&r| {
                let rp = c.nodes[r as usize].name.trim_end_matches('/');
                path == rp || path.starts_with(&format!("{rp}/"))
            })
        })
        .max_by_key(|c| c.nodes.len())
        .cloned()
}

pub fn resolve(cats: &[Arc<Catalog>], path: &str) -> Found {
    let path = nfc(path.trim_end_matches('/'));
    let Some(c) = catalog_for(cats, &path) else { return Found::Unknown };
    if space::find(&c, &path).is_some_and(|i| c.nodes[i as usize].is_dir) {
        return Found::Exact(path);
    }
    // Moved or renamed: a folder whose name contains the wanted name, up to 3 levels under PROJECTS.
    let Some(base_at) = path.find("/PROJECTS/") else { return Found::Missing };
    let base = &path[..base_at + "/PROJECTS".len()];
    let want = path.rsplit('/').next().unwrap_or("").to_lowercase();
    if want.chars().count() < 3 {
        return Found::Missing;
    }
    let mut best: Option<String> = None;
    for (i, n) in c.nodes.iter().enumerate() {
        if !n.is_dir || !n.name.to_lowercase().contains(&want) {
            continue;
        }
        let p = c.path_of(i as u32);
        let Some(below) = p.strip_prefix(&format!("{base}/")) else { continue };
        if below.split('/').count() > 3 {
            continue;
        }
        if best.as_ref().is_none_or(|b| p.len() < b.len()) {
            best = Some(p);
        }
    }
    best.map(Found::Moved).unwrap_or(Found::Missing)
}

/// (text dir, media folders, notes, how often it mentions PROJECTS, titles from the first "# " line)
type Raw = (String, Vec<String>, Vec<String>, usize, Vec<String>);

/// Finds projects in `root` (each folder with a CLAUDE.md).
pub fn discover(root: &Path, cats: &[Arc<Catalog>]) -> Vec<Project> {
    let mut found: Vec<Raw> = Vec::new();
    let Ok(rd) = fs::read_dir(root) else { return vec![] };
    let mut dirs: Vec<_> = rd.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect();
    dirs.sort();
    for dir in dirs {
        let name = nfc(&dir.file_name().unwrap_or_default().to_string_lossy());
        if name.starts_with('_') || name.starts_with('.') || name == "general" {
            continue;
        }
        let Ok(text) = fs::read_to_string(dir.join("CLAUDE.md")) else { continue };
        let mentions = text.matches("/PROJECTS/").count();
        let mut media = Vec::new();
        let mut notes = Vec::new();
        for p in media_paths(&text) {
            let got = match resolve(cats, &p) {
                Found::Exact(x) => Some(x),
                Found::Moved(x) => {
                    notes.push(format!("тека переїхала: {} → {}", short(&p), short(&x)));
                    Some(x)
                }
                Found::Missing => {
                    notes.push(format!("теку не знайдено: {}", short(&p)));
                    None
                }
                Found::Unknown => Some(p.clone()),
            };
            if let Some(x) = got
                && !media.contains(&x)
            {
                media.push(x);
            }
        }
        found.push((nfc(&dir.to_string_lossy()), media, notes, mentions, titles(&text)));
    }
    // Names: the media folder's name when free; the project that mentions it most wins.
    let mut order: Vec<usize> = (0..found.len()).collect();
    order.sort_by(|&a, &b| found[b].3.cmp(&found[a].3));
    let mut taken: Vec<String> = Vec::new();
    let mut names = vec![String::new(); found.len()];
    for i in order {
        let text_name = found[i].0.rsplit('/').next().unwrap_or("").to_string();
        let media_name = found[i].1.first().and_then(|m| m.rsplit('/').next()).map(str::to_string);
        let free = |n: &String| !taken.iter().any(|t| t.to_lowercase() == n.to_lowercase());
        let name = media_name.into_iter().chain(found[i].4.iter().cloned()).find(free).unwrap_or(text_name);
        taken.push(name.clone());
        names[i] = name;
    }
    found
        .into_iter()
        .zip(names)
        .map(|((text, media, notes, _, _), name)| {
            let id = format!("auto:{}", text.rsplit('/').next().unwrap_or(""));
            let mut folders = vec![text];
            folders.extend(media);
            Project { id, name, folders, notes, ..Default::default() }
        })
        .collect()
}

/// Names from the first `# ` heading: the short part before « — » without "(через BRAVO)", then the whole line.
pub fn titles(md: &str) -> Vec<String> {
    let Some(h) = md.lines().find_map(|l| l.strip_prefix("# ")) else { return vec![] };
    let h = nfc(h.trim());
    let h = h.strip_prefix("CLAUDE.md — ").unwrap_or(&h).trim().to_string();
    let mut short = h.split(" — ").next().unwrap_or(&h).to_string();
    if let Some(at) = short.find(" (") {
        short.truncate(at);
    }
    let short = short.trim().to_string();
    let full: String = if h.chars().count() > 48 { format!("{}…", h.chars().take(47).collect::<String>().trim_end()) } else { h.clone() };
    let mut out = Vec::new();
    for t in [short, full] {
        if !t.is_empty() && !out.contains(&t) {
            out.push(t);
        }
    }
    out
}

fn short(p: &str) -> String {
    p.split("/PROJECTS/").nth(1).unwrap_or(p).to_string()
}

/// Adds newly discovered projects; leaves the user's projects and removals alone. Returns how many were added.
pub fn merge(reg: &mut Registry, found: Vec<Project>) -> usize {
    let mut added = 0;
    for p in found {
        let known = reg.projects.iter().any(|q| q.id == p.id || q.name.to_lowercase() == p.name.to_lowercase());
        let gone = reg.dismissed.iter().any(|d| *d == p.id || d.to_lowercase() == p.name.to_lowercase());
        if !known && !gone {
            reg.projects.push(p);
            added += 1;
        }
    }
    added
}

/// Newest change time per project, from the catalogs (works for unplugged disks).
pub fn activity(reg: &Registry, cats: &[Arc<Catalog>]) -> HashMap<String, i64> {
    let mut out = HashMap::new();
    for p in &reg.projects {
        let mut best = 0i64;
        for f in &p.folders {
            let f = nfc(f);
            if let Some(c) = catalog_for(cats, &f)
                && let Some(i) = space::find(&c, &f)
            {
                best = best.max(c.space().newest[i as usize]);
            }
        }
        out.insert(p.id.clone(), best);
    }
    out
}

// MARK: file

pub fn load(file: &Path) -> Option<Registry> {
    serde_json::from_str(&fs::read_to_string(file).ok()?).ok()
}

pub fn save(file: &Path, reg: &Registry) -> Result<(), String> {
    if let Some(d) = file.parent() {
        fs::create_dir_all(d).map_err(|e| e.to_string())?;
    }
    let tmp = file.with_extension("json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(reg).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    fs::rename(&tmp, file).map_err(|e| e.to_string())
}

#[derive(Serialize)]
pub struct Loaded {
    pub registry: Registry,
    pub activity: HashMap<String, i64>,
    pub added: usize,
}

/// Earlier defaults (2026-12-04, two rounds) that the user didn't want: swap them, if untouched, for the current one.
fn migrate_smart(reg: &mut Registry) -> bool {
    const OLD: [&str; 6] = [
        "3_final відео за останні 30 днів", "2_IN REVIEW відео", "1_draft відео за останні 7 днів",
        "сьогодні", ">1гб", "pdf за останні 30 днів",
    ];
    let before = reg.smart.len();
    reg.smart.retain(|s| !(s.id.starts_with("default-") && OLD.contains(&s.query.as_str())));
    if reg.smart.len() == before {
        return false;
    }
    for d in default_smart().into_iter().rev() {
        if !reg.smart.iter().any(|s| s.query == d.query) {
            reg.smart.insert(0, d);
        }
    }
    true
}

/// Opens the registry; a missing file means a first start with the default smart folder.
/// Projects are discovered only when asked (`rediscover`): the user keeps his own favourites instead.
pub fn open(file: &Path, root: &Path, rediscover: bool) -> Result<Loaded, String> {
    let cats = index::catalogs();
    let existing = load(file);
    let fresh = existing.is_none();
    let mut reg = existing.unwrap_or_default();
    let mut added = 0;
    if !fresh && migrate_smart(&mut reg) {
        save(file, &reg)?;
    }
    if fresh {
        reg.smart = default_smart();
    }
    if rediscover {
        added = merge(&mut reg, discover(root, &cats));
    }
    if fresh || rediscover {
        save(file, &reg)?;
    }
    let activity = activity(&reg, &cats);
    Ok(Loaded { registry: reg, activity, added })
}

// MARK: filter by project (T8)

use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};

type Cached = (Instant, (PathBuf, PathBuf), Vec<Project>);

fn source_slot() -> &'static Mutex<Option<(PathBuf, PathBuf)>> {
    static S: Mutex<Option<(PathBuf, PathBuf)>> = Mutex::new(None);
    &S
}

fn cache_slot() -> &'static Mutex<Option<Cached>> {
    static C: Mutex<Option<Cached>> = Mutex::new(None);
    &C
}

/// Where the filter takes projects from: the registry file and the folder with project texts.
/// Without a call: `~/Library/Application Support/Rustlift/projects.json` and `~/Documents/Claude/Projects`.
pub fn set_source(file: &Path, root: &Path) {
    *source_slot().lock().unwrap() = Some((file.to_path_buf(), root.to_path_buf()));
    *cache_slot().lock().unwrap() = None;
}

fn source() -> (PathBuf, PathBuf) {
    if let Some(s) = source_slot().lock().unwrap().clone() {
        return s;
    }
    let home = PathBuf::from(std::env::var("HOME").unwrap_or_default());
    (home.join("Library/Application Support/Rustlift/projects.json"), home.join("Documents/Claude/Projects"))
}

/// Projects the filter knows: the registry's own first, then ones read from each project's CLAUDE.md
/// (in memory only — the registry and the sidebar stay as the user left them). Remembered for 10 minutes.
pub fn for_filter() -> Vec<Project> {
    let src = source();
    if let Some((at, key, list)) = cache_slot().lock().unwrap().as_ref()
        && *key == src
        && at.elapsed() < Duration::from_secs(600)
    {
        return list.clone();
    }
    let reg = load(&src.0).unwrap_or_default();
    let mut tmp = Registry { projects: reg.projects, dismissed: reg.dismissed, ..Default::default() };
    merge(&mut tmp, discover(&src.1, &index::catalogs()));
    let list: Vec<Project> = tmp.projects.into_iter().map(|mut p| {
        p.folders = p.folders.iter().map(|f| nfc(f.trim_end_matches('/'))).collect();
        p
    }).collect();
    *cache_slot().lock().unwrap() = Some((Instant::now(), src, list.clone()));
    list
}

fn tokens(s: &str) -> Vec<String> {
    nfc(s).to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|t| !t.is_empty()).map(str::to_string).collect()
}

/// Names a project answers to, each as words: its own name, then the last part of each folder.
/// The bool says whether it is the project's name (a name beats a folder on a tie).
fn keys(p: &Project) -> Vec<(Vec<String>, bool)> {
    let mut out: Vec<(Vec<String>, bool)> = Vec::new();
    let mut add = |t: Vec<String>, own: bool| {
        if !t.is_empty() && !out.iter().any(|(k, _)| *k == t) {
            out.push((t, own));
        }
    };
    add(tokens(&p.name), true);
    for f in &p.folders {
        add(tokens(f.rsplit('/').next().unwrap_or("")), false);
    }
    out
}

fn lev(a: &[char], b: &[char]) -> usize {
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    for (i, ca) in a.iter().enumerate() {
        let mut cur = vec![i + 1; b.len() + 1];
        for (j, cb) in b.iter().enumerate() {
            cur[j + 1] = (prev[j] + (ca != cb) as usize).min(prev[j + 1] + 1).min(cur[j] + 1);
        }
        prev = cur;
    }
    prev[b.len()]
}

/// How well a typed `#…` fits one key (lower is better), or None.
/// 0 whole name, 2 start of the name, 4 start of a word in it, 6 one typo (from 4 letters).
fn hash_score(t: &str, key: &[String]) -> Option<u32> {
    let joined: String = key.concat();
    if joined == t {
        return Some(0);
    }
    if joined.starts_with(t) {
        return Some(2);
    }
    if key.iter().any(|k| k.starts_with(t)) {
        return Some(4);
    }
    let tc: Vec<char> = t.chars().collect();
    let jc: Vec<char> = joined.chars().collect();
    if tc.len() >= 4 {
        let lo = tc.len().saturating_sub(1).max(1);
        let hi = (tc.len() + 1).min(jc.len());
        if (lo..=hi).any(|n| lev(&tc, &jc[..n]) <= 1) {
            return Some(6);
        }
    }
    None
}

/// Every project a typed `#…` could mean, best first: (project, score).
pub fn suggest_in(list: &[Project], typed: &str, limit: usize) -> Vec<(Project, u32)> {
    let raw: String = tokens(typed.trim_start_matches('#')).concat();
    let mut out: Vec<(Project, u32, usize)> = Vec::new();
    for (i, p) in list.iter().enumerate() {
        let mut best: Option<u32> = None;
        for (k, own) in keys(p) {
            for t in [raw.clone(), index::swap_layout(&raw)] {
                if t.is_empty() {
                    continue;
                }
                if let Some(s) = hash_score(&t, &k) {
                    let s = s + if own { 0 } else { 1 };
                    best = Some(best.map_or(s, |b| b.min(s)));
                }
            }
        }
        if raw.is_empty() {
            best = Some(8);
        }
        if let Some(s) = best {
            out.push((p.clone(), s, i));
        }
    }
    out.sort_by_key(|(_, s, i)| (*s, *i));
    out.into_iter().take(limit).map(|(p, s, _)| (p, s)).collect()
}

pub fn suggest(typed: &str, limit: usize) -> Vec<(Project, u32)> {
    suggest_in(&for_filter(), typed, limit)
}

/// The one project a `#…` means (at least two letters), if any.
pub fn find_hash_in(list: &[Project], typed: &str) -> Option<Project> {
    if tokens(typed.trim_start_matches('#')).concat().chars().count() < 2 {
        return None;
    }
    suggest_in(list, typed, 1).into_iter().next().map(|(p, _)| p)
}

/// Case endings a project name can take in a sentence: «альфатеха», «стану», «маркетингу», «насті».
const ENDINGS: &[&str] = &["", "а", "я", "у", "ю", "ом", "ем", "єм", "ою", "ею", "і", "ї", "и", "е", "ові", "еві", "ах", "ях", "ам", "ям", "ами", "ями", "ів", "їв", "s"];

fn word_is(t: &str, k: &str) -> bool {
    if k.chars().count() < 3 || k.chars().all(|c| c.is_ascii_digit()) {
        return t == k;
    }
    let mut bases = vec![k.to_string()];
    if let Some(last) = k.chars().last()
        && "аяоеиіїьйєу".contains(last)
    {
        let b: String = k.chars().take(k.chars().count() - 1).collect();
        if b.chars().count() >= 3 {
            bases.push(b);
        }
    }
    [t.to_string(), index::swap_layout(t)]
        .iter()
        .any(|t| bases.iter().any(|b| t.strip_prefix(b.as_str()).is_some_and(|rest| ENDINGS.contains(&rest))))
}

/// A project named by the words starting at `at` («фінали альфатеха», «у проєкті жк обліт»):
/// (project, how many words it took). The longest name wins.
pub fn find_in_words(list: &[Project], words: &[String], at: usize) -> Option<(Project, usize)> {
    let mut best: Option<(Project, usize)> = None;
    for p in list {
        for (k, _) in keys(p) {
            let n = k.len();
            if at + n > words.len() || best.as_ref().is_some_and(|(_, m)| *m >= n) {
                continue;
            }
            // A one-word name needs at least 3 letters: «жк» alone is not a project.
            if n == 1 && k[0].chars().count() < 3 {
                continue;
            }
            if k.iter().zip(&words[at..at + n]).all(|(kw, w)| word_is(&nfc(w).to_lowercase(), kw)) {
                best = Some((p.clone(), n));
            }
        }
    }
    best
}

/// Folders of the named projects (exact name first, then as if typed after `#`). Unknown names are returned apart.
pub fn folders_for(list: &[Project], names: &[String]) -> (Vec<String>, Vec<(String, Option<String>)>) {
    let mut folders = Vec::new();
    let mut resolved = Vec::new();
    for n in names {
        let p = list.iter().find(|p| p.name.to_lowercase() == n.to_lowercase()).cloned().or_else(|| find_hash_in(list, n));
        match p {
            Some(p) => {
                for f in &p.folders {
                    if !folders.contains(f) {
                        folders.push(f.clone());
                    }
                }
                resolved.push((n.clone(), Some(p.name.clone())));
            }
            None => resolved.push((n.clone(), None)),
        }
    }
    (folders, resolved)
}

/// Whether a search word only repeats a project's name («альфатех», «альфатеха»): such a word is dropped
/// from a plan that already filters by that project (Claude tends to keep it).
pub fn names_word(p: &Project, w: &str) -> bool {
    let w = nfc(w).to_lowercase();
    keys(p).iter().flat_map(|(k, _)| k.iter()).any(|k| {
        k.chars().count() >= 3 && (word_is(&w, k) || (w.chars().count() >= 4 && k.starts_with(&w)))
    })
}

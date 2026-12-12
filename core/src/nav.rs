//! Navigation (T13): the history of opened folders with a fuzzy jump (⌘P), and «what changed today» across every
//! plugged-in disk, from the catalogs plus the live changes the window saw since it started.

use crate::assistant::{Ymd, days_from_civil};
use crate::index::{self, Catalog};
use crate::volumes::{self, Volume};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use unicode_normalization::UnicodeNormalization;

pub const MAX_VISITS: usize = 3000;
/// Fewer history hits than this → folders from the catalogs are added.
pub const FEW: usize = 8;

pub fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn low(s: &str) -> String {
    s.nfc().collect::<String>().to_lowercase()
}

fn file_name(p: &str) -> String {
    Path::new(p).file_name().map(|n| n.to_string_lossy().nfc().collect()).unwrap_or_else(|| p.to_string())
}

// MARK: history

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Visit {
    pub path: String,
    pub count: u32,
    pub last: i64,
}

impl Visit {
    /// Frequency × recency, like zoxide.
    pub fn weight(&self, now: i64) -> f64 {
        let age = (now - self.last).max(0);
        let fresh = match age {
            a if a < 3600 => 4.0,
            a if a < 86_400 => 2.0,
            a if a < 7 * 86_400 => 1.0,
            a if a < 30 * 86_400 => 0.5,
            _ => 0.25,
        };
        (1.0 + self.count as f64).ln() * fresh
    }
}

#[derive(Default, Debug)]
pub struct History {
    pub file: Option<PathBuf>,
    pub visits: Vec<Visit>,
}

impl History {
    pub fn open(file: &Path) -> History {
        let visits = fs::read(file).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        History { file: Some(file.to_path_buf()), visits }
    }

    pub fn save(&self) -> io::Result<()> {
        let Some(f) = &self.file else { return Ok(()) };
        if let Some(d) = f.parent() {
            fs::create_dir_all(d)?;
        }
        let tmp = f.with_extension("json.tmp");
        fs::write(&tmp, serde_json::to_vec(&self.visits)?)?;
        fs::rename(tmp, f)
    }

    /// One more visit; the same folder in NFC or NFD is one entry.
    pub fn visit(&mut self, path: &str, at: i64) {
        let key = low(path);
        if let Some(v) = self.visits.iter_mut().find(|v| low(&v.path) == key) {
            v.count = v.count.saturating_add(1);
            v.last = at;
            v.path = path.to_string();
        } else {
            self.visits.push(Visit { path: path.to_string(), count: 1, last: at });
        }
        if self.visits.len() > MAX_VISITS {
            self.visits.sort_by(|a, b| b.weight(at).total_cmp(&a.weight(at)));
            self.visits.truncate(MAX_VISITS);
        }
    }

    pub fn forget(&mut self, paths: &HashSet<String>) -> bool {
        let n = self.visits.len();
        self.visits.retain(|v| !paths.contains(&v.path));
        n != self.visits.len()
    }
}

fn history() -> &'static Mutex<History> {
    static H: OnceLock<Mutex<History>> = OnceLock::new();
    H.get_or_init(|| Mutex::new(History::default()))
}

/// Opens the history file for the app (once; later calls switch the file, used by selftest).
pub fn open_global(file: &Path) -> usize {
    let mut h = history().lock().unwrap();
    *h = History::open(file);
    h.visits.len()
}

pub fn visit_global(path: &str) -> Result<usize, String> {
    let mut h = history().lock().unwrap();
    h.visit(path, now());
    h.save().map_err(|e| e.to_string())?;
    Ok(h.visits.len())
}

// MARK: where a path lives

/// "here" (exists), "drawer" (its disk is unplugged) or "gone" (its disk is here, the folder is not).
pub fn where_is(path: &str, vols: &[Volume]) -> (&'static str, String) {
    let p = Path::new(path);
    let disk = vols
        .iter()
        .filter(|v| !v.path.is_empty() && p.starts_with(&v.path))
        .max_by_key(|v| (Path::new(&v.path).components().count(), v.online));
    if p.exists() {
        return ("here", disk.map(|v| v.name.clone()).unwrap_or_default());
    }
    match disk {
        Some(v) if !v.online => ("drawer", v.name.clone()),
        Some(v) if v.path != "/" => ("gone", v.name.clone()),
        _ => {
            // A disk the registry doesn't know: /Volumes/X with nothing mounted there is in the drawer.
            let mut c = p.components();
            if p.starts_with("/Volumes") && c.nth(2).is_some() {
                let top: PathBuf = p.components().take(3).collect();
                if !top.exists() {
                    return ("drawer", file_name(&top.to_string_lossy()));
                }
            }
            ("gone", String::new())
        }
    }
}

// MARK: fuzzy match

/// Letters of `w` appear in `hay` in order.
fn subsequence(w: &str, hay: &str) -> bool {
    let mut it = hay.chars();
    w.chars().all(|c| it.any(|h| h == c))
}

/// How well one query word (and the same keys in the other layout) fits a folder: 0 = not at all.
pub fn word_score(name: &str, path: &str, w: &(String, String)) -> f64 {
    let mut best: f64 = 0.0;
    for cand in [&w.0, &w.1] {
        if cand.is_empty() {
            continue;
        }
        let s = if name.starts_with(cand.as_str()) {
            3.0
        } else if name.contains(cand.as_str()) {
            2.0
        } else if path.contains(cand.as_str()) {
            1.0
        } else if cand.chars().count() >= 2 && subsequence(cand, name) {
            0.6
        } else {
            0.0
        };
        best = best.max(s);
    }
    best
}

pub fn words(query: &str) -> Vec<(String, String)> {
    query
        .split_whitespace()
        .map(|w| {
            let t = low(w);
            let alt = index::swap_layout(&t);
            (t, alt)
        })
        .collect()
}

/// Sum of word scores, or `None` if any word fails.
pub fn match_score(path: &str, ws: &[(String, String)]) -> Option<f64> {
    let p = low(path);
    let name = file_name(&p);
    let mut sum = 0.0;
    for w in ws {
        let s = word_score(&name, &p, w);
        if s == 0.0 {
            return None;
        }
        sum += s;
    }
    Some(sum)
}

// MARK: ⌘P

#[derive(Serialize, Debug, Clone)]
pub struct JumpHit {
    pub path: String,
    pub name: String,
    pub volume: String,
    /// "here" | "drawer"
    pub state: String,
    /// "history" | "catalog"
    pub source: String,
    pub visits: u32,
    pub last: i64,
    pub score: f64,
}

#[derive(Serialize, Debug, Default)]
pub struct Jump {
    pub hits: Vec<JumpHit>,
    /// History entries whose folders are gone from a plugged-in disk (dropped from the history).
    pub forgotten: usize,
    pub millis: f64,
}

/// History first (fuzzy × weight), then catalog folders when the history has fewer than `FEW`.
pub fn jump(h: &mut History, query: &str, limit: usize, vols: &[Volume], at: i64) -> Jump {
    let t0 = Instant::now();
    let ws = words(query);
    let mut hits = Vec::new();
    let mut gone = HashSet::new();
    for v in &h.visits {
        let Some(m) = (if ws.is_empty() { Some(1.0) } else { match_score(&v.path, &ws) }) else { continue };
        let (state, volume) = where_is(&v.path, vols);
        if state == "gone" {
            gone.insert(v.path.clone());
            continue;
        }
        hits.push(JumpHit {
            path: v.path.clone(),
            name: file_name(&v.path),
            volume,
            state: state.into(),
            source: "history".into(),
            visits: v.count,
            last: v.last,
            score: m * (0.5 + v.weight(at)),
        });
    }
    hits.sort_by(|a, b| b.score.total_cmp(&a.score).then(b.last.cmp(&a.last)));
    hits.truncate(limit);
    let forgotten = gone.len();
    if forgotten > 0 && h.forget(&gone) {
        let _ = h.save();
    }
    if hits.len() < FEW.min(limit) && !ws.is_empty() {
        let have: HashSet<String> = hits.iter().map(|x| low(&x.path)).collect();
        let mut q = index::Query { dirs_only: true, ..Default::default() };
        for w in query.split_whitespace() {
            q.add_word(w);
        }
        // Score and sort first; the disk is asked whether a folder still exists only for the ones shown
        // (hundreds of `exists` on an external disk cost ~150 ms).
        let mut extra: Vec<(f64, index::Hit)> = index::search_query(&q, 400)
            .hits
            .into_iter()
            .filter(|x| !have.contains(&low(&x.path)) && !is_service(&x.path))
            .filter_map(|x| Some((match_score(&x.path, &ws)?, x)))
            .collect();
        extra.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.path.len().cmp(&b.1.path.len())));
        let want = limit.saturating_sub(hits.len());
        for (m, x) in extra {
            if hits.len() >= limit || want == 0 {
                break;
            }
            let state = if Path::new(&x.path).exists() {
                "here"
            } else if vols.iter().any(|v| v.online && volumes::key(v) == x.uuid) {
                continue; // the catalog is older than the disk
            } else {
                "drawer"
            };
            hits.push(JumpHit {
                name: file_name(&x.path),
                volume: x.volume,
                state: state.into(),
                source: "catalog".into(),
                visits: 0,
                last: x.mtime,
                score: m,
                path: x.path,
            });
        }
    }
    Jump { hits, forgotten, millis: t0.elapsed().as_secs_f64() * 1000.0 }
}

pub fn jump_global(query: &str, limit: usize, vols: &[Volume]) -> Jump {
    let mut h = history().lock().unwrap();
    jump(&mut h, query, limit, vols, now())
}

// MARK: what changed

/// Local day boundaries: "today" → [00:00 today, ∞), "yesterday" → [00:00 yesterday, 00:00 today),
/// "week" → [Monday 00:00, ∞). `gmtoff` — seconds east of UTC.
pub fn range(name: &str, today: Ymd, gmtoff: i64) -> (i64, i64) {
    let days = days_from_civil(today);
    let start = days * 86_400 - gmtoff;
    match name {
        "yesterday" => (start - 86_400, start),
        "week" => {
            // 1970-01-01 was a Thursday: (days + 3) mod 7 = days since Monday.
            let monday = days - (days + 3).rem_euclid(7);
            (monday * 86_400 - gmtoff, 0)
        }
        _ => (start, 0),
    }
}

const SERVICE_DIRS: &[&str] = &[
    "library", "target", "node_modules", "deriveddata", "__pycache__", "cache", "caches", "cacheclip", "render cache", "$recycle.bin",
    "system volume information",
];
const SERVICE_ENDS: &[&str] = &[".tmp", ".part", ".crdownload", ".swp", ".noindex", ".app", ".photoslibrary", ".download"];

/// macOS and build bookkeeping, not the user's work: hidden names, Library, target, node_modules, caches, packages.
pub fn is_service(path: &str) -> bool {
    for c in Path::new(path).components() {
        let std::path::Component::Normal(n) = c else { continue };
        let n = n.to_string_lossy().to_lowercase();
        if n.starts_with('.') || n.starts_with("~$") || SERVICE_DIRS.contains(&n.as_str()) || SERVICE_ENDS.iter().any(|e| n.ends_with(e)) {
            return true;
        }
        if n.starts_with(".rlconv-") || n.starts_with(".rlarc-") || n.starts_with(".rlren-") {
            return true;
        }
    }
    false
}

#[derive(Serialize, Debug, Clone)]
pub struct ChFile {
    pub name: String,
    pub path: String,
    pub size: u64,
    pub mtime: i64,
}

#[derive(Serialize, Debug, Clone)]
pub struct ChGroup {
    pub volume: String,
    pub folder: String,
    pub count: usize,
    pub bytes: u64,
    pub latest: i64,
    pub files: Vec<ChFile>,
}

#[derive(Serialize, Debug, Default)]
pub struct Changes {
    pub from: i64,
    pub to: i64,
    pub total: usize,
    pub disks: usize,
    pub groups: Vec<ChGroup>,
    pub millis: f64,
}

pub const FILES_PER_GROUP: usize = 50;

fn catalog_online(c: &Catalog, vols: &[Volume]) -> bool {
    if let Some(v) = vols.iter().find(|v| volumes::key(v) == c.uuid) {
        return v.online;
    }
    c.nodes.iter().filter(|n| n.parent == u32::MAX).any(|n| Path::new(&n.name).exists())
}

fn in_range(t: i64, from: i64, to: i64) -> bool {
    t >= from && (to == 0 || t < to)
}

/// Files changed in [from, to) on the plugged-in disks' catalogs, plus `live` paths (stat'ed now).
pub fn changed(cats: &[Arc<Catalog>], from: i64, to: i64, vols: &[Volume], live: &[String]) -> Changes {
    let t0 = Instant::now();
    // (volume, folder) → files
    let mut groups: HashMap<(String, String), Vec<ChFile>> = HashMap::new();
    let mut seen: HashSet<String> = HashSet::new();
    for c in cats {
        if !catalog_online(c, vols) {
            continue;
        }
        for (i, n) in c.nodes.iter().enumerate() {
            if n.is_dir || !in_range(n.mtime, from, to) || n.name.starts_with('.') {
                continue;
            }
            let path = c.path_of(i as u32);
            if is_service(&path) || !seen.insert(path.clone()) {
                continue;
            }
            let folder = Path::new(&path).parent().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
            groups.entry((c.name.clone(), folder)).or_default().push(ChFile { name: n.name.clone(), path, size: n.size, mtime: n.mtime });
        }
    }
    for p in live {
        let path: String = p.nfc().collect();
        if seen.contains(&path) || is_service(&path) {
            continue;
        }
        let Ok(m) = fs::symlink_metadata(p) else { continue };
        if !m.is_file() {
            continue;
        }
        let secs = |t: io::Result<SystemTime>| t.ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs() as i64).unwrap_or(0);
        let t = secs(m.modified()).max(secs(m.created()));
        if !in_range(t, from, to) {
            continue;
        }
        let disk = vols
            .iter()
            .filter(|v| v.online && !v.path.is_empty() && Path::new(&path).starts_with(&v.path))
            .max_by_key(|v| v.path.len())
            .map(|v| v.name.clone())
            .or_else(|| cats.iter().find(|c| c.nodes.iter().any(|n| n.parent == u32::MAX && path.starts_with(&n.name))).map(|c| c.name.clone()))
            .unwrap_or_else(|| "Мак".into());
        seen.insert(path.clone());
        let folder = Path::new(&path).parent().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
        groups.entry((disk, folder)).or_default().push(ChFile { name: file_name(&path), path, size: m.len(), mtime: t });
    }
    let mut out: Vec<ChGroup> = groups
        .into_iter()
        .map(|((volume, folder), mut files)| {
            files.sort_by(|a, b| b.mtime.cmp(&a.mtime).then(a.name.cmp(&b.name)));
            let count = files.len();
            let bytes = files.iter().map(|f| f.size).sum();
            let latest = files.first().map(|f| f.mtime).unwrap_or(0);
            files.truncate(FILES_PER_GROUP);
            ChGroup { volume, folder, count, bytes, latest, files }
        })
        .collect();
    out.sort_by(|a, b| b.latest.cmp(&a.latest).then(a.folder.cmp(&b.folder)));
    let total = out.iter().map(|g| g.count).sum();
    let disks = out.iter().map(|g| g.volume.as_str()).collect::<HashSet<_>>().len();
    Changes { from, to, total, disks, groups: out, millis: t0.elapsed().as_secs_f64() * 1000.0 }
}

pub fn changed_named(name: &str, vols: &[Volume], live: &[String]) -> Changes {
    let (today, off) = crate::assistant::local_today();
    let (from, to) = range(name, today, off);
    changed(&index::catalogs(), from, to, vols, live)
}

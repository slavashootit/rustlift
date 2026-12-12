//! Disk catalogs: parallel scan, compact on-disk format, fast name search across every disk,
//! including disks that are unplugged right now.

use serde::Serialize;
use std::collections::{HashMap, VecDeque};
use std::fs::{self, File};
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, RwLock};
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};
use unicode_normalization::UnicodeNormalization;

const NO_PARENT: u32 = u32::MAX;
const MAGIC: &[u8; 5] = b"RLIX1";
pub const SKIP: &[&str] = &[
    ".Spotlight-V100", ".fseventsd", ".Trashes", ".DocumentRevisions-V100", ".TemporaryItems", ".git",
    "node_modules", "__pycache__", ".venv", "DerivedData", "$RECYCLE.BIN", "System Volume Information",
];

#[derive(Clone, Debug)]
pub struct Node {
    pub parent: u32,
    pub is_dir: bool,
    pub size: u64,
    pub mtime: i64,
    /// NFC; for a root node this is the root's full path.
    pub name: String,
}

pub struct Catalog {
    pub uuid: String,
    pub name: String,
    pub scanned_at: i64,
    pub nodes: Vec<Node>,
    /// Lowercased NFC names, parallel to `nodes`, for matching.
    lower: Vec<String>,
    /// Folder sizes for the space map, computed on first use.
    space: OnceLock<crate::space::Agg>,
}

impl Catalog {
    pub fn new(uuid: &str, name: &str, scanned_at: i64, nodes: Vec<Node>) -> Self {
        let lower = nodes.iter().map(|n| n.name.to_lowercase()).collect();
        Catalog { uuid: uuid.into(), name: name.into(), scanned_at, nodes, lower, space: OnceLock::new() }
    }

    pub fn space(&self) -> &crate::space::Agg {
        self.space.get_or_init(|| crate::space::Agg::build(self))
    }

    pub fn path_of(&self, mut i: u32) -> String {
        let mut parts = Vec::new();
        while i != NO_PARENT {
            let n = &self.nodes[i as usize];
            parts.push(n.name.as_str());
            i = n.parent;
        }
        parts.reverse();
        let mut p = PathBuf::new();
        for s in parts {
            p.push(s);
        }
        p.to_string_lossy().into_owned()
    }

    pub fn save(&self, file: &Path) -> io::Result<()> {
        if let Some(d) = file.parent() {
            fs::create_dir_all(d)?;
        }
        let tmp = file.with_extension("rlix.tmp");
        {
            let mut w = BufWriter::new(File::create(&tmp)?);
            w.write_all(MAGIC)?;
            for s in [&self.uuid, &self.name] {
                w.write_all(&(s.len() as u16).to_le_bytes())?;
                w.write_all(s.as_bytes())?;
            }
            w.write_all(&self.scanned_at.to_le_bytes())?;
            w.write_all(&(self.nodes.len() as u32).to_le_bytes())?;
            for n in &self.nodes {
                w.write_all(&n.parent.to_le_bytes())?;
                w.write_all(&[n.is_dir as u8])?;
                w.write_all(&n.size.to_le_bytes())?;
                w.write_all(&n.mtime.to_le_bytes())?;
                let b = n.name.as_bytes();
                let len = b.len().min(u16::MAX as usize);
                w.write_all(&(len as u16).to_le_bytes())?;
                w.write_all(&b[..len])?;
            }
            w.flush()?;
        }
        fs::rename(tmp, file)
    }

    pub fn load(file: &Path) -> io::Result<Catalog> {
        let mut r = BufReader::new(File::open(file)?);
        let mut magic = [0u8; 5];
        r.read_exact(&mut magic)?;
        if &magic != MAGIC {
            return Err(io::Error::other("не каталог Rustlift"));
        }
        fn u16le(r: &mut impl Read) -> io::Result<u16> { let mut b = [0; 2]; r.read_exact(&mut b)?; Ok(u16::from_le_bytes(b)) }
        fn u32le(r: &mut impl Read) -> io::Result<u32> { let mut b = [0; 4]; r.read_exact(&mut b)?; Ok(u32::from_le_bytes(b)) }
        fn u64le(r: &mut impl Read) -> io::Result<u64> { let mut b = [0; 8]; r.read_exact(&mut b)?; Ok(u64::from_le_bytes(b)) }
        fn string(r: &mut impl Read, len: usize) -> io::Result<String> {
            let mut b = vec![0; len];
            r.read_exact(&mut b)?;
            Ok(String::from_utf8_lossy(&b).into_owned())
        }
        let l = u16le(&mut r)? as usize;
        let uuid = string(&mut r, l)?;
        let l = u16le(&mut r)? as usize;
        let name = string(&mut r, l)?;
        let scanned_at = u64le(&mut r)? as i64;
        let count = u32le(&mut r)? as usize;
        let mut nodes = Vec::with_capacity(count);
        for _ in 0..count {
            let parent = u32le(&mut r)?;
            let mut flag = [0u8; 1];
            r.read_exact(&mut flag)?;
            let size = u64le(&mut r)?;
            let mtime = u64le(&mut r)? as i64;
            let l = u16le(&mut r)? as usize;
            nodes.push(Node { parent, is_dir: flag[0] == 1, size, mtime, name: string(&mut r, l)? });
        }
        Ok(Catalog::new(&uuid, &name, scanned_at, nodes))
    }
}

// MARK: scanning

/// Names stored on disk in decomposed form (NFD: macOS «й» as «и» + breve). The catalog keeps NFC, so the tally
/// is taken while scanning; «Безпечно вийняти» (T12) warns about them on exFAT without walking the disk again.
#[derive(Default)]
pub struct NfdTally {
    pub count: AtomicU64,
    pub samples: Mutex<Vec<String>>,
}

#[derive(Serialize, serde::Deserialize, Debug, Clone, Default)]
pub struct NfdInfo {
    pub count: u64,
    /// Up to 20 full paths, for the warning.
    pub samples: Vec<String>,
    pub scanned_at: i64,
}

impl NfdTally {
    fn note(&self, path: &Path) {
        self.count.fetch_add(1, Ordering::Relaxed);
        let mut s = self.samples.lock().unwrap();
        if s.len() < 20 {
            s.push(path.to_string_lossy().nfc().collect());
        }
    }
    pub fn info(&self, scanned_at: i64) -> NfdInfo {
        NfdInfo { count: self.count.load(Ordering::Relaxed), samples: self.samples.lock().unwrap().clone(), scanned_at }
    }
}

/// Walks `roots` in parallel and returns the flat node list. `seen` counts objects as they are found.
pub fn build(roots: &[PathBuf], skip: &[String], seen: &AtomicU64, stop: &AtomicBool) -> Vec<Node> {
    build_with(roots, skip, seen, stop, None)
}

/// `build` that also counts names stored as NFD.
pub fn build_with(roots: &[PathBuf], skip: &[String], seen: &AtomicU64, stop: &AtomicBool, nfd: Option<&NfdTally>) -> Vec<Node> {
    let nodes: Mutex<Vec<Node>> = Mutex::new(Vec::new());
    let queue: Mutex<VecDeque<(u32, PathBuf)>> = Mutex::new(VecDeque::new());
    let pending = AtomicUsize::new(0);
    let wake = Condvar::new();
    for root in roots {
        let Ok(m) = fs::metadata(root) else { continue };
        let mut ns = nodes.lock().unwrap();
        let idx = ns.len() as u32;
        ns.push(Node { parent: NO_PARENT, is_dir: true, size: 0, mtime: m.mtime(), name: root.to_string_lossy().into_owned() });
        if m.is_dir() {
            pending.fetch_add(1, Ordering::SeqCst);
            queue.lock().unwrap().push_back((idx, root.clone()));
        }
    }
    // Four readers at utility priority: the walk runs behind the user's work, and a spinning disk seeks less.
    let workers = thread::available_parallelism().map(|n| n.get()).unwrap_or(4).min(4);
    thread::scope(|s| {
        for _ in 0..workers {
            s.spawn(|| {
              // SAFETY: changes the scheduling class of this worker thread only.
              #[cfg(target_os = "macos")]
              unsafe { libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0); }
              loop {
                let job = {
                    let mut q = queue.lock().unwrap();
                    loop {
                        if let Some(j) = q.pop_front() {
                            break Some(j);
                        }
                        if pending.load(Ordering::SeqCst) == 0 {
                            break None;
                        }
                        q = wake.wait(q).unwrap();
                    }
                };
                let Some((parent, dir)) = job else {
                    wake.notify_all();
                    return;
                };
                let mut children = Vec::new();
                if !stop.load(Ordering::Relaxed)
                    && let Ok(rd) = fs::read_dir(&dir)
                {
                    {
                        for e in rd.flatten() {
                            let raw = e.file_name();
                            let lossy = raw.to_string_lossy();
                            let name: String = lossy.nfc().collect();
                            // AppleDouble "._x" and .DS_Store are macOS bookkeeping on exFAT, not the user's files.
                            if skip.contains(&name) || name.starts_with("._") || name == ".DS_Store" {
                                continue;
                            }
                            if let Some(t) = nfd
                                && name != lossy
                            {
                                t.note(&e.path());
                            }
                            let Ok(m) = e.metadata() else { continue };
                            let is_dir = m.is_dir() && !m.file_type().is_symlink();
                            children.push((Node { parent, is_dir, size: if is_dir { 0 } else { m.len() }, mtime: m.mtime(), name }, e.path()));
                        }
                    }
                }
                seen.fetch_add(children.len() as u64, Ordering::Relaxed);
                let mut subdirs = Vec::new();
                {
                    let mut ns = nodes.lock().unwrap();
                    for (n, p) in children {
                        let idx = ns.len() as u32;
                        if n.is_dir {
                            subdirs.push((idx, p));
                        }
                        ns.push(n);
                    }
                }
                {
                    let mut q = queue.lock().unwrap();
                    pending.fetch_add(subdirs.len(), Ordering::SeqCst);
                    q.extend(subdirs);
                    pending.fetch_sub(1, Ordering::SeqCst);
                }
                wake.notify_all();
              }
            });
        }
    });
    nodes.into_inner().unwrap()
}

// MARK: registry of catalogs and scans

#[derive(Default)]
pub struct Scan {
    pub seen: AtomicU64,
    pub running: AtomicBool,
    pub stop: AtomicBool,
}

struct State {
    dir: PathBuf,
    catalogs: RwLock<HashMap<String, Arc<Catalog>>>,
    scans: Mutex<HashMap<String, Arc<Scan>>>,
}

fn state() -> &'static OnceLock<State> {
    static S: OnceLock<State> = OnceLock::new();
    &S
}

/// Loads every saved catalog from `dir` (once per process).
pub fn init(dir: &Path) {
    // T28: the user's own spelling groups (`aliases.txt`), next to the index folder.
    if let Some(parent) = dir.parent() {
        crate::lexicon::load(&parent.join("aliases.txt"));
    }
    state().get_or_init(|| {
        let mut map = HashMap::new();
        if let Ok(rd) = fs::read_dir(dir) {
            for e in rd.flatten() {
                if e.path().extension().is_some_and(|x| x == "rlix")
                    && let Ok(c) = Catalog::load(&e.path())
                {
                    map.insert(c.uuid.clone(), Arc::new(c));
                }
            }
        }
        State { dir: dir.to_path_buf(), catalogs: RwLock::new(map), scans: Mutex::new(HashMap::new()) }
    });
}

fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn file_name_for(uuid: &str) -> String {
    let safe: String = uuid.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' }).collect();
    format!("{safe}.rlix")
}

fn nfd_file_for(uuid: &str) -> String {
    file_name_for(uuid).replace(".rlix", ".nfd.json")
}

/// NFD names found by the last scan of this disk; `None` when the catalog predates T12 (or there is none).
pub fn nfd_info(uuid: &str) -> Option<NfdInfo> {
    let st = state().get()?;
    serde_json::from_slice(&fs::read(st.dir.join(nfd_file_for(uuid))).ok()?).ok()
}

/// A scan of this disk is running right now (it reads the disk).
pub fn scanning(uuid: &str) -> bool {
    state().get().is_some_and(|st| st.scans.lock().unwrap().get(uuid).is_some_and(|s| s.running.load(Ordering::Relaxed)))
}

/// Stops a running scan of this disk (the old catalog stays).
pub fn stop_scan(uuid: &str) {
    if let Some(st) = state().get()
        && let Some(s) = st.scans.lock().unwrap().get(uuid)
    {
        s.stop.store(true, Ordering::Relaxed);
    }
}

/// Starts a background scan of one disk unless one is already running.
pub fn start_scan(uuid: String, name: String, roots: Vec<PathBuf>) -> bool {
    let Some(st) = state().get() else { return false };
    let scan = {
        let mut scans = st.scans.lock().unwrap();
        if scans.get(&uuid).is_some_and(|s| s.running.load(Ordering::Relaxed)) {
            return false;
        }
        let s = Arc::new(Scan::default());
        s.running.store(true, Ordering::Relaxed);
        scans.insert(uuid.clone(), s.clone());
        s
    };
    thread::spawn(move || {
        let started = now();
        let skip: Vec<String> = SKIP.iter().map(|s| s.to_string()).collect();
        let tally = NfdTally::default();
        let nodes = build_with(&roots, &skip, &scan.seen, &scan.stop, Some(&tally));
        if !scan.stop.load(Ordering::Relaxed) && !nodes.is_empty() {
            let t = now();
            let cat = Catalog::new(&uuid, &name, t, nodes);
            let _ = cat.save(&st.dir.join(file_name_for(&uuid)));
            if let Ok(b) = serde_json::to_vec(&tally.info(t)) {
                let _ = fs::write(st.dir.join(nfd_file_for(&uuid)), b);
            }
            st.catalogs.write().unwrap().insert(uuid.clone(), Arc::new(cat));
            // What the scan has seen is in the catalog now; the live layer keeps only what came after it started.
            live_purge_before(started);
        }
        scan.running.store(false, Ordering::Relaxed);
    });
    true
}

#[derive(Serialize)]
pub struct CatalogStatus {
    pub uuid: String,
    pub name: String,
    pub files: u64,
    pub scanned_at: i64,
    pub scanning: bool,
    pub seen: u64,
}

pub fn status() -> Vec<CatalogStatus> {
    let Some(st) = state().get() else { return vec![] };
    let cats = st.catalogs.read().unwrap();
    let scans = st.scans.lock().unwrap();
    let mut out: Vec<CatalogStatus> = cats
        .values()
        .map(|c| {
            let s = scans.get(&c.uuid);
            CatalogStatus {
                uuid: c.uuid.clone(),
                name: c.name.clone(),
                files: c.nodes.len() as u64,
                scanned_at: c.scanned_at,
                scanning: s.is_some_and(|s| s.running.load(Ordering::Relaxed)),
                seen: s.map(|s| s.seen.load(Ordering::Relaxed)).unwrap_or(0),
            }
        })
        .collect();
    for (uuid, s) in scans.iter() {
        if !cats.contains_key(uuid) && s.running.load(Ordering::Relaxed) {
            out.push(CatalogStatus { uuid: uuid.clone(), name: String::new(), files: 0, scanned_at: 0, scanning: true, seen: s.seen.load(Ordering::Relaxed) });
        }
    }
    out
}

pub fn catalogs() -> Vec<Arc<Catalog>> {
    state().get().map(|st| st.catalogs.read().unwrap().values().cloned().collect()).unwrap_or_default()
}

pub fn catalog(uuid: &str) -> Option<Arc<Catalog>> {
    state().get()?.catalogs.read().unwrap().get(uuid).cloned()
}

/// Drops a disk's catalog from memory and from disk (search stops finding its files).
pub fn forget(uuid: &str) {
    let Some(st) = state().get() else { return };
    stop_scan(uuid);
    st.catalogs.write().unwrap().remove(uuid);
    let _ = fs::remove_file(st.dir.join(file_name_for(uuid)));
    let _ = fs::remove_file(st.dir.join(nfd_file_for(uuid)));
}

/// Adds or replaces a catalog directly (used by tests and benchmarks).
pub fn insert(cat: Catalog) {
    if let Some(st) = state().get() {
        st.catalogs.write().unwrap().insert(cat.uuid.clone(), Arc::new(cat));
    }
}

// MARK: search

#[derive(Serialize, Debug, Clone)]
pub struct Hit {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub mtime: i64,
    pub uuid: String,
    pub volume: String,
}

#[derive(Serialize, Debug)]
pub struct Results {
    pub hits: Vec<Hit>,
    pub total: usize,
    pub millis: f64,
}

#[derive(Default, Debug, Clone)]
pub struct Query {
    pub words: Vec<(String, String)>, // (word, same keys in the other layout)
    /// Other spellings of each word (translation, transliteration, aliases — T28), same order as `words`; may be shorter.
    pub alts: Vec<Vec<String>>,
    pub exts: Vec<String>,
    pub min_size: u64,
    pub volume: Option<String>,
    pub dirs_only: bool,
    /// Only files with an ancestor folder of one of these names (lowercase, without leading `!` / `_`),
    /// e.g. render folders: `!RENDER`, `_RENDERS`, `renders`.
    pub in_dirs: Vec<String>,
    /// Unix seconds, inclusive range on modification time; 0 = open end.
    pub date_from: i64,
    pub date_to: i64,
    /// Only things inside one of these folders (full NFC paths): a project's text and media folders (T8).
    /// A path no catalog has leaves nothing, so an unknown project finds nothing rather than everything.
    pub under: Vec<String>,
    /// Files bigger than this are left out (0 = no limit) (T23).
    pub max_size: u64,
    /// Nothing whose name or folder path contains one of these words (T23: «без чернеток»).
    pub exclude: Vec<(String, String)>,
    /// "" = best match then newest; "size" = biggest first; "newest"; "oldest"; "name" (T23).
    pub sort: String,
}

/// Stands for a project that wasn't found: no catalog has this folder.
pub const NO_FOLDER: &str = "\u{0}нема-такого-проєкту";

impl Query {
    pub fn add_word(&mut self, w: &str) {
        let t: String = w.nfc().collect::<String>().to_lowercase();
        let alt = swap_layout(&t);
        self.words.push((t, alt));
    }

    /// A word that also matches under its other spellings (translation, transliteration).
    pub fn add_word_with_alts(&mut self, w: &str) {
        self.add_word(w);
        while self.alts.len() + 1 < self.words.len() {
            self.alts.push(Vec::new());
        }
        let t = self.words.last().map(|x| x.0.clone()).unwrap_or_default();
        self.alts.push(crate::lexicon::alternatives(&t));
    }
    fn is_empty(&self) -> bool {
        self.words.is_empty() && self.exts.is_empty() && self.min_size == 0 && !self.dirs_only && self.in_dirs.is_empty() && self.date_from == 0 && self.date_to == 0 && self.under.is_empty() && self.max_size == 0
    }

    /// Adds a word to leave out (both keyboard layouts, like search words).
    pub fn add_exclude(&mut self, w: &str) {
        let t: String = w.nfc().collect::<String>().to_lowercase();
        if t.is_empty() {
            return;
        }
        let alt = swap_layout(&t);
        self.exclude.push((t, alt));
    }
}

pub fn parse(q: &str) -> Query {
    let mut out = Query::default();
    for raw in q.split_whitespace() {
        let t: String = raw.nfc().collect::<String>().to_lowercase();
        if let Some(e) = t.strip_prefix('.').filter(|e| !e.is_empty() && !e.contains('.')) {
            out.exts.push(format!(".{e}"));
        } else if let Some(v) = t.strip_prefix('@').filter(|v| !v.is_empty()) {
            out.volume = Some(v.to_string());
        } else if let Some(sz) = t.strip_prefix('>').and_then(parse_size) {
            out.min_size = sz;
        } else if t == "тека" || t == "теки" || t == "folder" {
            out.dirs_only = true;
        } else if t.starts_with('#') {
            if t.chars().count() > 1 {
                let list = crate::projects::for_filter();
                let (f, _) = crate::projects::folders_for(&list, std::slice::from_ref(&t));
                if f.is_empty() { out.under.push(NO_FOLDER.into()) } else { out.under.extend(f) }
            }
        } else {
            let alt = swap_layout(&t);
            out.words.push((t, alt));
        }
    }
    out
}

fn parse_size(s: &str) -> Option<u64> {
    let units: [(&str, u64); 8] = [("тб", 1 << 40), ("гб", 1 << 30), ("мб", 1 << 20), ("кб", 1 << 10), ("tb", 1 << 40), ("gb", 1 << 30), ("mb", 1 << 20), ("kb", 1 << 10)];
    for (u, k) in units {
        if let Some(n) = s.strip_suffix(u) {
            return n.replace(',', ".").parse::<f64>().ok().map(|x| (x * k as f64) as u64);
        }
    }
    s.parse::<u64>().ok()
}

const EN: &str = "qwertyuiop[]asdfghjkl;'zxcvbnm,.`";
const UK: &str = "йцукенгшщзхїфівапролджєячсмитьбю'";

/// "ghbdtn" → "привіт" and back: the same keys pressed in the other layout.
pub fn swap_layout(s: &str) -> String {
    let en: Vec<char> = EN.chars().collect();
    let uk: Vec<char> = UK.chars().collect();
    s.chars()
        .map(|c| {
            if let Some(i) = en.iter().position(|&x| x == c) {
                uk[i]
            } else if let Some(i) = uk.iter().position(|&x| x == c) {
                en[i]
            } else {
                c
            }
        })
        .collect()
}

fn word_in(hay: &str, w: &(String, String)) -> bool {
    hay.contains(w.0.as_str()) || (w.1 != w.0 && hay.contains(w.1.as_str()))
}

/// The word or any of its other spellings.
fn word_or_alt_in(hay: &str, w: &(String, String), alts: Option<&Vec<String>>) -> bool {
    word_in(hay, w) || alts.is_some_and(|a| a.iter().any(|x| hay.contains(x.as_str())))
}

fn word_rank(low: &str, w: &(String, String)) -> u8 {
    let ext_less = low.rsplit_once('.').map(|(stem, _)| stem).unwrap_or(low);
    if low == w.0 || ext_less == w.0 {
        return 0;
    }
    if low.starts_with(w.0.as_str()) {
        return 1;
    }
    // Whole word inside the name ("кліп_дрон_01" for "дрон") beats a piece of a word.
    let bounded = low.match_indices(w.0.as_str()).any(|(i, _)| {
        let before = low[..i].chars().next_back();
        before.is_none_or(|c| !c.is_alphanumeric())
    });
    if bounded { 2 } else { 3 }
}

/// Two parallel passes: (1) a bitmask per node of which query words its own name contains,
/// (2) for nodes that match at least one word, the remaining words must be found in an ancestor's mask.
/// Whether folder `p` or one of its parents is named like one of `names` (case and leading `!`/`_` ignored).
fn inside(c: &Catalog, mut p: u32, names: &[String]) -> bool {
    while p != NO_PARENT {
        let low = &c.lower[p as usize];
        if names.iter().any(|n| low.trim_start_matches(['!', '_']) == n) {
            return true;
        }
        p = c.nodes[p as usize].parent;
    }
    false
}

/// Which nodes lie inside one of `folders` (the folders themselves don't count). None: the catalog has none of them.
fn inside_folders(c: &Catalog, folders: &[String]) -> Option<Vec<bool>> {
    let tops: Vec<u32> = folders.iter().filter_map(|f| crate::space::find(c, f)).filter(|&i| c.nodes[i as usize].is_dir).collect();
    if tops.is_empty() {
        return None;
    }
    let n = c.nodes.len();
    let mut ins = vec![false; n];
    for i in 0..n {
        let p = c.nodes[i].parent;
        if p == NO_PARENT {
            continue;
        }
        ins[i] = if (p as usize) < i {
            ins[p as usize] || tops.contains(&p)
        } else {
            // Parents are written before children; walk up if a hand-made catalog says otherwise.
            let mut a = p;
            let mut hit = false;
            while a != NO_PARENT && !hit {
                hit = tops.contains(&a);
                a = c.nodes[a as usize].parent;
            }
            hit
        };
    }
    Some(ins)
}

/// Whether the node's own name or a folder above it contains one of the words to leave out.
fn excluded(c: &Catalog, mut i: u32, words: &[(String, String)]) -> bool {
    while i != NO_PARENT {
        if words.iter().any(|w| word_in(&c.lower[i as usize], w)) {
            return true;
        }
        i = c.nodes[i as usize].parent;
        // The disk's root is a full path ("/Volumes/KINGSTON"): it never counts.
        if i != NO_PARENT && c.nodes[i as usize].parent == NO_PARENT {
            break;
        }
    }
    false
}

fn search_catalog(c: &Catalog, q: &Query, cap: usize) -> (Vec<(u8, u32)>, usize) {
    let within = if q.under.is_empty() { None } else {
        match inside_folders(c, &q.under) {
            Some(v) => Some(v),
            None => return (Vec::new(), 0),
        }
    };
    let within = &within;
    // Without words every hit ranks the same and the list is ordered by date: keep them all,
    // or the newest could be cut off by catalog order.
    let cap = if q.words.is_empty() || !q.sort.is_empty() { usize::MAX } else { cap };
    let n = c.nodes.len();
    let words = &q.words[..q.words.len().min(64)];
    let full: u64 = if words.is_empty() { 0 } else if words.len() == 64 { u64::MAX } else { (1u64 << words.len()) - 1 };
    let threads = thread::available_parallelism().map(|x| x.get()).unwrap_or(4).clamp(1, 8);
    let chunk = n.div_ceil(threads).max(1);
    let mut masks = vec![0u64; n];
    if !words.is_empty() {
        thread::scope(|s| {
            for (ci, part) in masks.chunks_mut(chunk).enumerate() {
                let start = ci * chunk;
                s.spawn(move || {
                    for (j, m) in part.iter_mut().enumerate() {
                        let low = &c.lower[start + j];
                        for (wi, w) in words.iter().enumerate() {
                            if word_or_alt_in(low, w, q.alts.get(wi)) {
                                *m |= 1 << wi;
                            }
                        }
                    }
                });
            }
        });
    }
    let masks = &masks;
    let filtered = !q.exts.is_empty() || q.date_from > 0 || q.date_to > 0 || q.min_size > 0 || q.dirs_only || !q.in_dirs.is_empty() || !q.under.is_empty() || q.max_size > 0;
    let parts: Vec<(Vec<(u8, u32)>, usize)> = thread::scope(|s| {
        let hs: Vec<_> = (0..n.div_ceil(chunk))
            .map(|ci| {
                s.spawn(move || {
                    let mut found = Vec::new();
                    let mut total = 0;
                    for i in ci * chunk..((ci + 1) * chunk).min(n) {
                        let node = &c.nodes[i];
                        if node.parent == NO_PARENT || (q.dirs_only && !node.is_dir) {
                            continue;
                        }
                        if within.as_ref().is_some_and(|w| !w[i]) {
                            continue;
                        }
                        if (q.date_from > 0 && node.mtime < q.date_from) || (q.date_to > 0 && node.mtime > q.date_to) {
                            continue;
                        }
                        if q.min_size > 0 && (node.is_dir || node.size < q.min_size) {
                            continue;
                        }
                        if q.max_size > 0 && (node.is_dir || node.size > q.max_size) {
                            continue;
                        }
                        let low = &c.lower[i];
                        if !q.exts.is_empty() && (node.is_dir || !q.exts.iter().any(|e| low.ends_with(e.as_str()))) {
                            continue;
                        }
                        if !q.in_dirs.is_empty() && !inside(c, node.parent, &q.in_dirs) {
                            continue;
                        }
                        if !q.exclude.is_empty() && excluded(c, i as u32, &q.exclude) {
                            continue;
                        }
                        let own = masks[i];
                        if full != 0 {
                            // Plain word search needs a word in the name itself (or every file in a matching
                            // folder would flood the list). With a filter, words may live only in the path:
                            // "відео демо 512" finds 20260930_105923.mp4 inside "Демо 512".
                            if own == 0 && !filtered {
                                continue;
                            }
                            let mut have = own;
                            let mut p = node.parent;
                            while have != full && p != NO_PARENT {
                                have |= masks[p as usize];
                                p = c.nodes[p as usize].parent;
                            }
                            if have != full {
                                continue;
                            }
                        }
                        total += 1;
                        let first = words.iter().enumerate().find(|(wi, _)| own & (1 << wi) != 0).map(|(_, w)| w);
                        let rank = first.map(|w| word_rank(low, w)).unwrap_or(3);
                        // Strong matches are always kept, weak ones up to the cap.
                        if rank <= 1 || found.len() < cap {
                            found.push((rank, i as u32));
                        }
                    }
                    (found, total)
                })
            })
            .collect();
        hs.into_iter().filter_map(|h| h.join().ok()).collect()
    });
    let total = parts.iter().map(|p| p.1).sum();
    let mut found: Vec<(u8, u32)> = parts.into_iter().flat_map(|p| p.0).collect();
    found.sort_by_key(|f| f.0);
    found.truncate(cap.saturating_mul(2));
    (found, total)
}

type PerCatalog = (Arc<Catalog>, Vec<(u8, u32)>, usize);

pub fn search(query: &str, limit: usize) -> Results {
    search_query(&parse(query), limit)
}

pub fn search_query(q: &Query, limit: usize) -> Results {
    let t0 = std::time::Instant::now();
    if q.is_empty() {
        return Results { hits: vec![], total: 0, millis: 0.0 };
    }
    let Some(st) = state().get() else { return Results { hits: vec![], total: 0, millis: 0.0 } };
    let cats: Vec<Arc<Catalog>> = st
        .catalogs
        .read()
        .unwrap()
        .values()
        .filter(|c| q.volume.as_ref().is_none_or(|v| c.name.to_lowercase().contains(v.as_str())))
        .cloned()
        .collect();
    let cap = 5000;
    let per: Vec<PerCatalog> = thread::scope(|s| {
        let hs: Vec<_> = cats.iter().map(|c| { s.spawn(move || { let (f, t) = search_catalog(c, q, cap); (c.clone(), f, t) }) }).collect();
        hs.into_iter().filter_map(|h| h.join().ok()).collect()
    });
    let total = per.iter().map(|p| p.2).sum();
    let mut all: Vec<(u8, i64, &Arc<Catalog>, u32)> = per
        .iter()
        .flat_map(|(c, f, _)| f.iter().map(move |&(r, i)| (r, c.nodes[i as usize].mtime, c, i)))
        .collect();
    match q.sort.as_str() {
        "size" => all.sort_by(|a, b| b.2.nodes[b.3 as usize].size.cmp(&a.2.nodes[a.3 as usize].size).then(b.1.cmp(&a.1))),
        "newest" => all.sort_by_key(|a| std::cmp::Reverse(a.1)),
        "oldest" => all.sort_by_key(|a| a.1),
        "name" => all.sort_by(|a, b| a.2.lower[a.3 as usize].cmp(&b.2.lower[b.3 as usize])),
        _ => all.sort_by(|a, b| a.0.cmp(&b.0).then(b.1.cmp(&a.1))),
    }
    let mut hits: Vec<Hit> = all
        .into_iter()
        .take(limit)
        .map(|(_, _, c, i)| {
            let n = &c.nodes[i as usize];
            Hit { name: n.name.clone(), path: c.path_of(i), is_dir: n.is_dir, size: n.size, mtime: n.mtime, uuid: c.uuid.clone(), volume: c.name.clone() }
        })
        .collect();
    let mut total = total;
    merge_live(q, &cats, &mut hits, &mut total, limit);
    Results { hits, total, millis: t0.elapsed().as_secs_f64() * 1000.0 }
}


// MARK: live layer (T28)
//
// Files created, changed, renamed or deleted after a disk was scanned: FSEvents tell the window, the window tells us the
// paths, and we remember what is there now. Search looks at the catalog and at this layer, so a file rendered a second ago
// is found at once; a full rescan (or the next one) folds everything into the catalog and the layer is emptied.

#[derive(Clone, Debug)]
struct LiveEntry {
    name: String,
    is_dir: bool,
    size: u64,
    mtime: i64,
    seen: i64,
    deleted: bool,
}

fn live() -> &'static RwLock<std::collections::HashMap<String, LiveEntry>> {
    static L: OnceLock<RwLock<std::collections::HashMap<String, LiveEntry>>> = OnceLock::new();
    L.get_or_init(|| RwLock::new(std::collections::HashMap::new()))
}

const LIVE_CAP: usize = 20_000;

fn live_noise(p: &str) -> bool {
    p.contains("/.") || p.contains("/Library/") || p.contains("/node_modules/") || p.contains("/target/") || p.contains("/._")
}

/// Looks at these paths now: present ones are remembered with their size and time, gone ones as deleted. Returns how many were kept.
pub fn live_add(paths: &[String]) -> usize {
    let t = now();
    let mut keep: Vec<(String, LiveEntry)> = Vec::new();
    for raw in paths {
        let p: String = raw.nfc().collect();
        if live_noise(&p) {
            continue;
        }
        let name = Path::new(&p).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        if name.is_empty() {
            continue;
        }
        match fs::symlink_metadata(&p) {
            Ok(m) => {
                let mtime = m.modified().ok().and_then(|x| x.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs() as i64).unwrap_or(t);
                keep.push((p, LiveEntry { name, is_dir: m.is_dir(), size: if m.is_dir() { 0 } else { m.len() }, mtime, seen: t, deleted: false }));
            }
            Err(_) => keep.push((p, LiveEntry { name, is_dir: false, size: 0, mtime: t, seen: t, deleted: true })),
        }
    }
    let n = keep.len();
    let mut l = live().write().unwrap();
    for (p, e) in keep {
        l.insert(p, e);
    }
    if l.len() > LIVE_CAP {
        let mut by_age: Vec<(String, i64)> = l.iter().map(|(k, v)| (k.clone(), v.seen)).collect();
        by_age.sort_by_key(|x| x.1);
        for (k, _) in by_age.into_iter().take(LIVE_CAP / 4) {
            l.remove(&k);
        }
    }
    n
}

/// A scan that began at `t` has seen everything the layer learned before `t`.
pub fn live_purge_before(t: i64) {
    live().write().unwrap().retain(|_, e| e.seen >= t);
}

/// Everything in the layer (tests, status).
pub fn live_count() -> usize {
    live().read().unwrap().len()
}

fn live_matches(path: &str, e: &LiveEntry, q: &Query, volume: &str) -> bool {
    if let Some(v) = &q.volume
        && !volume.to_lowercase().contains(v.as_str())
    {
        return false;
    }
    if q.dirs_only && !e.is_dir {
        return false;
    }
    let low_name = e.name.to_lowercase();
    if !q.exts.is_empty() && (e.is_dir || !q.exts.iter().any(|x| low_name.ends_with(x.as_str()))) {
        return false;
    }
    if (q.min_size > 0 && e.size < q.min_size) || (q.max_size > 0 && e.size > q.max_size) {
        return false;
    }
    if (q.date_from > 0 && e.mtime < q.date_from) || (q.date_to > 0 && e.mtime > q.date_to) {
        return false;
    }
    if !q.under.is_empty() && !q.under.iter().any(|u| path.starts_with(u.as_str())) {
        return false;
    }
    let low_path = path.to_lowercase();
    if !q.in_dirs.is_empty() {
        let dirs = low_path.rsplit_once('/').map(|x| x.0).unwrap_or("");
        let hit = dirs.split('/').any(|c| q.in_dirs.iter().any(|d| c.trim_start_matches(['!', '_']) == d.as_str()));
        if !hit {
            return false;
        }
    }
    if q.exclude.iter().any(|w| word_in(&low_path, w)) {
        return false;
    }
    if !q.words.is_empty() {
        let filtered = !q.exts.is_empty() || q.date_from > 0 || q.date_to > 0 || q.min_size > 0 || q.dirs_only || !q.in_dirs.is_empty() || !q.under.is_empty() || q.max_size > 0;
        let own_any = q.words.iter().enumerate().any(|(i, w)| word_or_alt_in(&low_name, w, q.alts.get(i)));
        if !own_any && !filtered {
            return false;
        }
        if !q.words.iter().enumerate().all(|(i, w)| word_or_alt_in(&low_path, w, q.alts.get(i))) {
            return false;
        }
    }
    true
}

/// Puts the live layer into a finished list: new and changed files in, deleted ones out, the order kept as asked.
fn merge_live(q: &Query, cats: &[Arc<Catalog>], hits: &mut Vec<Hit>, total: &mut usize, limit: usize) {
    let l = live().read().unwrap();
    if l.is_empty() {
        return;
    }
    // Which disk a path lives on: the root node whose path is the longest prefix.
    let roots: Vec<(String, String, String)> = cats
        .iter()
        .flat_map(|c| c.nodes.iter().filter(|n| n.parent == NO_PARENT).map(move |n| (n.name.clone(), c.uuid.clone(), c.name.clone())))
        .collect();
    let mut fresh: Vec<Hit> = Vec::new();
    let mut gone: std::collections::HashSet<&str> = std::collections::HashSet::new();
    for (p, e) in l.iter() {
        gone.insert(p.as_str());
        if e.deleted {
            continue;
        }
        let Some((_, uuid, vol)) = roots.iter().filter(|r| p == &r.0 || p.starts_with(&format!("{}/", r.0.trim_end_matches('/')))).max_by_key(|r| r.0.len()) else { continue };
        if live_matches(p, e, q, vol) {
            fresh.push(Hit { name: e.name.clone(), path: p.clone(), is_dir: e.is_dir, size: e.size, mtime: e.mtime, uuid: uuid.clone(), volume: vol.clone() });
        }
    }
    if fresh.is_empty() && !hits.iter().any(|h| gone.contains(h.path.as_str())) {
        return;
    }
    let before = hits.len();
    hits.retain(|h| !gone.contains(h.path.as_str()));
    *total = total.saturating_sub(before - hits.len());
    *total += fresh.len();
    fresh.sort_by_key(|h| std::cmp::Reverse(h.mtime));
    match q.sort.as_str() {
        "size" => { hits.extend(fresh); hits.sort_by(|a, b| b.size.cmp(&a.size).then(b.mtime.cmp(&a.mtime))) }
        "newest" => { hits.extend(fresh); hits.sort_by_key(|h| std::cmp::Reverse(h.mtime)) }
        "oldest" => { hits.extend(fresh); hits.sort_by_key(|h| h.mtime) }
        "name" => { hits.extend(fresh); hits.sort_by_key(|h| h.name.to_lowercase()) }
        _ => { fresh.append(hits); *hits = fresh; }
    }
    hits.truncate(limit);
}

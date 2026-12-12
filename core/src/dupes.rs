//! Duplicate files across every catalogued disk. Candidates come from the catalogs (same size),
//! files on plugged-in disks are confirmed by content: a partial hash (first + last 64 KB + size),
//! then a full hash only where partials match. Copies on unplugged disks are "probable":
//! same size and same name. Hashes are cached by path + size + modification time.

use crate::index::Catalog;
use crate::space::{KINDS, kind_of};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Instant;

const NONE: u32 = u32::MAX;
pub const EDGE: u64 = 64 * 1024;
const CHUNK: usize = 1 << 20;
const MAX_GROUPS: usize = 5000;

// MARK: xxHash64

const P1: u64 = 0x9E37_79B1_85EB_CA87;
const P2: u64 = 0xC2B2_AE3D_27D4_EB4F;
const P3: u64 = 0x1656_67B1_9E37_79F9;
const P4: u64 = 0x85EB_CA77_C2B2_AE63;
const P5: u64 = 0x27D4_EB2F_1656_67C5;

fn round(acc: u64, input: u64) -> u64 {
    acc.wrapping_add(input.wrapping_mul(P2)).rotate_left(31).wrapping_mul(P1)
}

fn merge(acc: u64, v: u64) -> u64 {
    (acc ^ round(0, v)).wrapping_mul(P1).wrapping_add(P4)
}

fn le64(b: &[u8]) -> u64 {
    u64::from_le_bytes(b[..8].try_into().unwrap())
}

/// Streaming xxHash64 (seed 0 unless given).
pub struct Xxh64 {
    v: [u64; 4],
    seed: u64,
    total: u64,
    buf: [u8; 32],
    len: usize,
}

impl Xxh64 {
    pub fn new(seed: u64) -> Self {
        Xxh64 {
            v: [seed.wrapping_add(P1).wrapping_add(P2), seed.wrapping_add(P2), seed, seed.wrapping_sub(P1)],
            seed,
            total: 0,
            buf: [0; 32],
            len: 0,
        }
    }

    fn stripe(v: &mut [u64; 4], b: &[u8]) {
        for (k, lane) in v.iter_mut().enumerate() {
            *lane = round(*lane, le64(&b[k * 8..]));
        }
    }

    pub fn update(&mut self, mut data: &[u8]) {
        self.total += data.len() as u64;
        if self.len > 0 {
            let take = (32 - self.len).min(data.len());
            self.buf[self.len..self.len + take].copy_from_slice(&data[..take]);
            self.len += take;
            data = &data[take..];
            if self.len < 32 {
                return;
            }
            let buf = self.buf;
            Self::stripe(&mut self.v, &buf);
            self.len = 0;
        }
        while data.len() >= 32 {
            Self::stripe(&mut self.v, &data[..32]);
            data = &data[32..];
        }
        self.buf[..data.len()].copy_from_slice(data);
        self.len = data.len();
    }

    pub fn digest(&self) -> u64 {
        let [v1, v2, v3, v4] = self.v;
        let mut h = if self.total >= 32 {
            let mut h = v1.rotate_left(1).wrapping_add(v2.rotate_left(7)).wrapping_add(v3.rotate_left(12)).wrapping_add(v4.rotate_left(18));
            for v in self.v {
                h = merge(h, v);
            }
            h
        } else {
            self.seed.wrapping_add(P5)
        };
        h = h.wrapping_add(self.total);
        let mut rest = &self.buf[..self.len];
        while rest.len() >= 8 {
            h ^= round(0, le64(rest));
            h = h.rotate_left(27).wrapping_mul(P1).wrapping_add(P4);
            rest = &rest[8..];
        }
        if rest.len() >= 4 {
            h ^= (u32::from_le_bytes(rest[..4].try_into().unwrap()) as u64).wrapping_mul(P1);
            h = h.rotate_left(23).wrapping_mul(P2).wrapping_add(P3);
            rest = &rest[4..];
        }
        for &b in rest {
            h ^= (b as u64).wrapping_mul(P5);
            h = h.rotate_left(11).wrapping_mul(P1);
        }
        h ^= h >> 33;
        h = h.wrapping_mul(P2);
        h ^= h >> 29;
        h = h.wrapping_mul(P3);
        h ^ (h >> 32)
    }
}

pub fn xxh64(data: &[u8]) -> u64 {
    let mut h = Xxh64::new(0);
    h.update(data);
    h.digest()
}

/// First and last 64 KB plus the size. For files up to 128 KB this covers the whole file.
pub fn partial_hash(path: &Path, size: u64) -> io::Result<u64> {
    let mut f = File::open(path)?;
    let mut h = Xxh64::new(0);
    h.update(&size.to_le_bytes());
    let head = size.min(EDGE) as usize;
    let mut buf = vec![0u8; head];
    f.read_exact(&mut buf)?;
    h.update(&buf);
    if size > EDGE {
        let tail_from = size.saturating_sub(EDGE).max(EDGE);
        let mut tail = vec![0u8; (size - tail_from) as usize];
        f.seek(SeekFrom::Start(tail_from))?;
        f.read_exact(&mut tail)?;
        h.update(&tail);
    }
    Ok(h.digest())
}

/// Whole-file hash; `None` when stopped. `read` counts bytes for progress.
pub fn full_hash(path: &Path, stop: &AtomicBool, read: &AtomicU64) -> io::Result<Option<u64>> {
    let mut f = File::open(path)?;
    let mut h = Xxh64::new(0);
    let mut buf = vec![0u8; CHUNK];
    loop {
        if stop.load(Ordering::Relaxed) {
            return Ok(None);
        }
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
        read.fetch_add(n as u64, Ordering::Relaxed);
    }
    Ok(Some(h.digest()))
}

// MARK: cache

#[derive(Serialize, Deserialize, Clone, Copy, Default)]
pub struct Cached {
    pub size: u64,
    pub mtime: i64,
    #[serde(default)]
    pub partial: Option<u64>,
    #[serde(default)]
    pub full: Option<u64>,
}

#[derive(Default)]
pub struct Cache {
    pub map: HashMap<String, Cached>,
    file: Option<PathBuf>,
}

impl Cache {
    pub fn load(file: &Path) -> Cache {
        let map = fs::read(file).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        Cache { map, file: Some(file.to_path_buf()) }
    }

    pub fn memory() -> Cache {
        Cache::default()
    }

    fn get(&self, path: &str, size: u64, mtime: i64) -> Cached {
        match self.map.get(path) {
            Some(c) if c.size == size && c.mtime == mtime => *c,
            _ => Cached { size, mtime, partial: None, full: None },
        }
    }

    pub fn save(&self) {
        let Some(f) = &self.file else { return };
        if let Some(d) = f.parent() {
            let _ = fs::create_dir_all(d);
        }
        if let Ok(b) = serde_json::to_vec(&self.map) {
            let tmp = f.with_extension("json.tmp");
            if fs::write(&tmp, b).is_ok() {
                let _ = fs::rename(tmp, f);
            }
        }
    }
}

// MARK: progress

#[derive(Default)]
pub struct Progress {
    pub stop: AtomicBool,
    pub phase: AtomicUsize,
    pub total_files: AtomicU64,
    pub done_files: AtomicU64,
    pub total_bytes: AtomicU64,
    pub done_bytes: AtomicU64,
}

pub const PHASES: [&str; 4] = ["size", "partial", "full", "done"];

#[derive(Serialize, Debug)]
pub struct Status {
    pub running: bool,
    pub phase: &'static str,
    pub total_files: u64,
    pub done_files: u64,
    pub total_bytes: u64,
    pub done_bytes: u64,
    pub has_result: bool,
}

impl Progress {
    fn set(&self, phase: usize, files: u64, bytes: u64) {
        self.phase.store(phase, Ordering::Relaxed);
        self.total_files.store(files, Ordering::Relaxed);
        self.done_files.store(0, Ordering::Relaxed);
        self.total_bytes.store(bytes, Ordering::Relaxed);
        self.done_bytes.store(0, Ordering::Relaxed);
    }
}

// MARK: report

#[derive(Serialize, Debug, Clone)]
pub struct Place {
    pub path: String,
    pub name: String,
    pub uuid: String,
    pub volume: String,
    pub mtime: i64,
    pub online: bool,
    /// Content confirmed by the full hash.
    pub sure: bool,
}

#[derive(Serialize, Debug, Clone)]
pub struct Group {
    pub size: u64,
    pub name: String,
    pub kind: &'static str,
    /// Every copy confirmed by content.
    pub sure: bool,
    pub hash: String,
    pub copies: Vec<Place>,
    /// size × (copies − 1)
    pub wasted: u64,
    /// Copy to keep, and why.
    pub keep: usize,
    pub why: &'static str,
}

#[derive(Serialize, Debug, Default)]
pub struct Report {
    pub groups: Vec<Group>,
    pub group_count: usize,
    pub wasted: u64,
    pub sure_wasted: u64,
    pub candidates: usize,
    pub hashed_bytes: u64,
    pub cache_hits: u64,
    pub millis: f64,
    pub cancelled: bool,
    pub min_bytes: u64,
}

// MARK: search

const BUNDLES: &[&str] = &[
    "app", "photoslibrary", "fcpbundle", "logicx", "musiclibrary", "tvlibrary", "imovielibrary", "band", "framework", "bundle",
    "plugin", "kext", "xcarchive", "dSYM",
];
const CODE_DIRS: &[&str] = &["target", "build", "node_modules", "DerivedData", "Pods", "vendor", ".git"];
const SYSTEM_ROOTS: &[&str] = &["/Applications", "/Library", "/System", "/private", "/usr", "/opt"];

/// Skips hidden files, bundle contents, code build folders and system places.
fn eligible(c: &Catalog, i: u32) -> bool {
    let n = &c.nodes[i as usize];
    if n.name.starts_with('.') {
        return false;
    }
    let mut p = n.parent;
    while p != NONE && (p as usize) < c.nodes.len() {
        let d = &c.nodes[p as usize];
        if d.parent == NONE {
            let root = d.name.trim_end_matches('/');
            return !SYSTEM_ROOTS.iter().any(|s| root == *s || root.starts_with(&format!("{s}/")));
        }
        if d.name.starts_with('.') || CODE_DIRS.contains(&d.name.as_str()) {
            return false;
        }
        if let Some((_, ext)) = d.name.rsplit_once('.')
            && BUNDLES.iter().any(|b| b.eq_ignore_ascii_case(ext))
        {
            return false;
        }
        p = d.parent;
    }
    true
}

fn root_of(c: &Catalog, mut i: u32) -> u32 {
    while c.nodes[i as usize].parent != NONE {
        i = c.nodes[i as usize].parent;
    }
    i
}

/// Archive-like disk names: the copy there is the one to keep.
pub fn archive_disk(name: &str) -> bool {
    let l = name.to_lowercase();
    ["архів", "archive", "backup", "бекап", "резерв"].iter().any(|w| l.contains(w))
}

struct Cand {
    path: String,
    name: String,
    lower: String,
    uuid: String,
    volume: String,
    size: u64,
    mtime: i64,
    online: bool,
    /// File's own mtime on disk in nanoseconds (cache key), when online.
    disk_mtime: i64,
    partial: Option<u64>,
    full: Option<u64>,
}

/// Runs `f` over `items` on up to `threads` threads, keeping the order of results.
fn par_map<T: Sync, R: Send>(items: &[T], threads: usize, f: impl Fn(&T) -> R + Sync) -> Vec<R> {
    let next = AtomicUsize::new(0);
    let out: Mutex<Vec<(usize, R)>> = Mutex::new(Vec::with_capacity(items.len()));
    thread::scope(|s| {
        for _ in 0..threads.max(1).min(items.len().max(1)) {
            s.spawn(|| {
                let mut local = Vec::new();
                loop {
                    let i = next.fetch_add(1, Ordering::Relaxed);
                    if i >= items.len() {
                        break;
                    }
                    local.push((i, f(&items[i])));
                }
                out.lock().unwrap().extend(local);
            });
        }
    });
    let mut v = out.into_inner().unwrap();
    v.sort_by_key(|(i, _)| *i);
    v.into_iter().map(|(_, r)| r).collect()
}

fn threads() -> usize {
    thread::available_parallelism().map(|n| n.get()).unwrap_or(4).min(6)
}

/// Finds duplicates in `cats`. Reads only files on plugged-in disks, never writes to them.
pub fn find(cats: &[Arc<Catalog>], min_bytes: u64, cache: &mut Cache, p: &Progress) -> Report {
    let t0 = Instant::now();
    p.set(0, 0, 0);
    // 1. Same size across all catalogs.
    let mut by_size: HashMap<u64, Vec<(usize, u32)>> = HashMap::new();
    for (ci, c) in cats.iter().enumerate() {
        for (i, n) in c.nodes.iter().enumerate() {
            if !n.is_dir && n.size >= min_bytes.max(1) {
                by_size.entry(n.size).or_default().push((ci, i as u32));
            }
        }
    }
    by_size.retain(|_, v| v.len() >= 2);
    let mut root_online: HashMap<(usize, u32), bool> = HashMap::new();
    let mut seen_paths: HashSet<String> = HashSet::new();
    let mut buckets: Vec<Vec<Cand>> = Vec::new();
    let mut sizes: Vec<u64> = by_size.keys().copied().collect();
    sizes.sort_unstable_by(|a, b| b.cmp(a));
    for size in sizes {
        let mut b = Vec::new();
        for &(ci, i) in &by_size[&size] {
            let c = &cats[ci];
            if !eligible(c, i) {
                continue;
            }
            let path = c.path_of(i);
            if !seen_paths.insert(path.clone()) {
                continue;
            }
            let r = root_of(c, i);
            let online_root = *root_online.entry((ci, r)).or_insert_with(|| Path::new(&c.nodes[r as usize].name).is_dir());
            let mut online = false;
            let mut disk_mtime = 0;
            if online_root && let Ok(m) = fs::metadata(&path)
                && m.is_file()
                && m.len() == size
            {
                online = true;
                disk_mtime = m.mtime().wrapping_mul(1_000_000_000).wrapping_add(m.mtime_nsec());
            }
            if online_root && !online {
                continue; // gone or changed since the catalog: not a copy any more
            }
            let n = &c.nodes[i as usize];
            b.push(Cand {
                lower: n.name.to_lowercase(),
                name: n.name.clone(),
                path,
                uuid: c.uuid.clone(),
                volume: c.name.clone(),
                size,
                mtime: n.mtime,
                online,
                disk_mtime,
                partial: None,
                full: None,
            });
        }
        if b.len() >= 2 {
            buckets.push(b);
        }
    }
    let candidates = buckets.iter().map(Vec::len).sum();
    let hashed = AtomicU64::new(0);
    let hits = AtomicU64::new(0);

    // 2. Partial hash for plugged-in files that share a size with another plugged-in file.
    let mut todo: Vec<(usize, usize)> = Vec::new();
    for (bi, b) in buckets.iter_mut().enumerate() {
        if b.iter().filter(|c| c.online).count() < 2 {
            continue;
        }
        for (ki, c) in b.iter_mut().enumerate().filter(|(_, c)| c.online) {
            let cached = cache.get(&c.path, c.size, c.disk_mtime);
            c.full = cached.full;
            match cached.partial {
                Some(h) => {
                    c.partial = Some(h);
                    hits.fetch_add(1, Ordering::Relaxed);
                }
                None => todo.push((bi, ki)),
            }
        }
    }
    let edge_bytes = |s: u64| s.min(2 * EDGE);
    p.set(1, todo.len() as u64, todo.iter().map(|&(b, k)| edge_bytes(buckets[b][k].size)).sum());
    let parts = par_map(&todo, threads(), |&(b, k)| {
        if p.stop.load(Ordering::Relaxed) {
            return None;
        }
        let c = &buckets[b][k];
        let r = partial_hash(Path::new(&c.path), c.size).ok();
        p.done_files.fetch_add(1, Ordering::Relaxed);
        p.done_bytes.fetch_add(edge_bytes(c.size), Ordering::Relaxed);
        hashed.fetch_add(edge_bytes(c.size), Ordering::Relaxed);
        r
    });
    for (&(b, k), h) in todo.iter().zip(parts) {
        buckets[b][k].partial = h;
        if h.is_some() {
            let c = &buckets[b][k];
            let e = cache.map.entry(c.path.clone()).or_insert(Cached { size: c.size, mtime: c.disk_mtime, partial: None, full: None });
            *e = Cached { size: c.size, mtime: c.disk_mtime, partial: h, full: None };
        }
    }

    cache.save();

    // 3. Full hash only where partial hashes match (small files: the partial already covers them).
    let mut todo: Vec<(usize, usize)> = Vec::new();
    for (bi, b) in buckets.iter_mut().enumerate() {
        let mut count: HashMap<u64, usize> = HashMap::new();
        for c in b.iter() {
            if let Some(h) = c.partial {
                *count.entry(h).or_default() += 1;
            }
        }
        for (ki, c) in b.iter_mut().enumerate() {
            let Some(h) = c.partial else { continue };
            if count[&h] < 2 {
                continue;
            }
            if c.size <= 2 * EDGE {
                c.full = Some(h);
            } else if c.full.is_some() {
                hits.fetch_add(1, Ordering::Relaxed);
            } else {
                todo.push((bi, ki));
            }
        }
    }
    p.set(2, todo.len() as u64, todo.iter().map(|&(b, k)| buckets[b][k].size).sum());
    let fulls = par_map(&todo, threads(), |&(b, k)| {
        let c = &buckets[b][k];
        let r = full_hash(Path::new(&c.path), &p.stop, &p.done_bytes).ok().flatten();
        p.done_files.fetch_add(1, Ordering::Relaxed);
        if r.is_some() {
            hashed.fetch_add(c.size, Ordering::Relaxed);
        }
        r
    });
    for (&(b, k), h) in todo.iter().zip(fulls) {
        buckets[b][k].full = h;
        if let Some(h) = h {
            let c = &buckets[b][k];
            if let Some(e) = cache.map.get_mut(&c.path) {
                e.full = Some(h);
            }
        }
    }
    cache.save();

    // 4. Groups: confirmed by content, then probable copies on unplugged disks by size + name.
    let mut groups = Vec::new();
    for b in buckets {
        let mut by_hash: HashMap<u64, Vec<usize>> = HashMap::new();
        for (k, c) in b.iter().enumerate() {
            if c.online
                && let Some(h) = c.full
            {
                by_hash.entry(h).or_default().push(k);
            }
        }
        let mut used = vec![false; b.len()];
        let mut sure: Vec<(u64, Vec<usize>)> = by_hash.into_iter().filter(|(_, v)| v.len() >= 2).collect();
        sure.sort_by_key(|(_, v)| v[0]);
        for (_, v) in &sure {
            v.iter().for_each(|&k| used[k] = true);
        }
        // Offline copies join a confirmed group that has a file with the same name.
        let mut joined: Vec<Vec<usize>> = vec![Vec::new(); sure.len()];
        for (k, c) in b.iter().enumerate().filter(|(_, c)| !c.online) {
            if let Some(g) = sure.iter().position(|(_, v)| v.iter().any(|&m| b[m].lower == c.lower)) {
                joined[g].push(k);
                used[k] = true;
            }
        }
        for ((h, v), extra) in sure.into_iter().zip(joined) {
            groups.push(make_group(&b, &v, &extra, format!("{h:016x}")));
        }
        // Left over: by name, at least one copy on an unplugged disk.
        let mut by_name: HashMap<&str, Vec<usize>> = HashMap::new();
        for (k, c) in b.iter().enumerate() {
            if !used[k] {
                by_name.entry(c.lower.as_str()).or_default().push(k);
            }
        }
        let mut probable: Vec<Vec<usize>> = by_name.into_values().filter(|v| v.len() >= 2 && v.iter().any(|&k| !b[k].online)).collect();
        probable.sort_by_key(|v| v[0]);
        for v in probable {
            groups.push(make_group(&b, &[], &v, String::new()));
        }
    }
    groups.sort_by(|a, b| b.wasted.cmp(&a.wasted).then_with(|| a.name.cmp(&b.name)));
    let wasted = groups.iter().map(|g| g.wasted).sum();
    let sure_wasted = groups.iter().map(|g| g.size * (g.copies.iter().filter(|c| c.sure).count().max(1) as u64 - 1)).sum();
    let group_count = groups.len();
    groups.truncate(MAX_GROUPS);
    p.phase.store(3, Ordering::Relaxed);
    Report {
        groups,
        group_count,
        wasted,
        sure_wasted,
        candidates,
        hashed_bytes: hashed.into_inner(),
        cache_hits: hits.into_inner(),
        millis: t0.elapsed().as_secs_f64() * 1000.0,
        cancelled: p.stop.load(Ordering::Relaxed),
        min_bytes,
    }
}

fn make_group(b: &[Cand], sure: &[usize], probable: &[usize], hash: String) -> Group {
    let mut copies: Vec<Place> = sure
        .iter()
        .map(|&k| (k, true))
        .chain(probable.iter().map(|&k| (k, false)))
        .map(|(k, s)| {
            let c = &b[k];
            Place { path: c.path.clone(), name: c.name.clone(), uuid: c.uuid.clone(), volume: c.volume.clone(), mtime: c.mtime, online: c.online, sure: s }
        })
        .collect();
    copies.sort_by(|x, y| y.sure.cmp(&x.sure).then_with(|| x.volume.cmp(&y.volume)).then_with(|| x.path.cmp(&y.path)));
    let (keep, why) = suggest_keep(&copies);
    let size = b[sure.first().or(probable.first()).copied().unwrap_or(0)].size;
    Group {
        size,
        name: copies[keep].name.clone(),
        kind: KINDS[kind_of(&copies[keep].name)],
        sure: probable.is_empty(),
        hash,
        wasted: size * (copies.len() as u64 - 1),
        keep,
        why,
        copies,
    }
}

/// Which copy to keep: on an archive disk, else the oldest, else the shortest path.
pub fn suggest_keep(copies: &[Place]) -> (usize, &'static str) {
    if let Some(i) = copies.iter().position(|c| archive_disk(&c.volume)) {
        return (i, "на архівному диску");
    }
    let oldest = copies.iter().map(|c| c.mtime).min().unwrap_or(0);
    let same_age = copies.iter().all(|c| c.mtime == oldest);
    let i = (0..copies.len())
        .min_by(|&a, &b| copies[a].mtime.cmp(&copies[b].mtime).then_with(|| copies[a].path.len().cmp(&copies[b].path.len())))
        .unwrap_or(0);
    (i, if same_age { "коротший шлях" } else { "найстаріша" })
}

// MARK: background job

struct Job {
    /// Catalogs searched; empty = all (T12 asks whether a disk is being read).
    uuids: Vec<String>,
    progress: Arc<Progress>,
    running: Arc<AtomicBool>,
    result: Arc<Mutex<Option<Report>>>,
}

static JOB: Mutex<Option<Job>> = Mutex::new(None);

/// Starts a search in the background. `uuids` empty = every catalog. Returns false if one is already running.
pub fn start(min_bytes: u64, uuids: Vec<String>, cache_file: Option<PathBuf>) -> bool {
    let mut job = JOB.lock().unwrap();
    if job.as_ref().is_some_and(|j| j.running.load(Ordering::SeqCst)) {
        return false;
    }
    let progress = Arc::new(Progress::default());
    let running = Arc::new(AtomicBool::new(true));
    let result = Arc::new(Mutex::new(None));
    let (p, r, out) = (progress.clone(), running.clone(), result.clone());
    let wanted = uuids.clone();
    thread::spawn(move || {
        let cats: Vec<Arc<Catalog>> =
            crate::index::catalogs().into_iter().filter(|c| uuids.is_empty() || uuids.contains(&c.uuid)).collect();
        let mut cache = cache_file.map(|f| Cache::load(&f)).unwrap_or_default();
        let rep = find(&cats, min_bytes, &mut cache, &p);
        *out.lock().unwrap() = Some(rep);
        r.store(false, Ordering::SeqCst);
    });
    *job = Some(Job { uuids: wanted, progress, running, result });
    true
}

pub fn status() -> Status {
    let job = JOB.lock().unwrap();
    match job.as_ref() {
        None => Status { running: false, phase: "idle", total_files: 0, done_files: 0, total_bytes: 0, done_bytes: 0, has_result: false },
        Some(j) => {
            let p = &j.progress;
            Status {
                running: j.running.load(Ordering::SeqCst),
                phase: PHASES[p.phase.load(Ordering::Relaxed).min(3)],
                total_files: p.total_files.load(Ordering::Relaxed),
                done_files: p.done_files.load(Ordering::Relaxed),
                total_bytes: p.total_bytes.load(Ordering::Relaxed),
                done_bytes: p.done_bytes.load(Ordering::Relaxed),
                has_result: j.result.lock().unwrap().is_some(),
            }
        }
    }
}

/// A duplicate search is reading this disk right now (T12): it is running and covers this catalog.
pub fn busy_on(uuid: &str) -> Option<f64> {
    let job = JOB.lock().unwrap();
    let j = job.as_ref()?;
    if !j.running.load(Ordering::SeqCst) || !(j.uuids.is_empty() || j.uuids.iter().any(|u| u == uuid)) {
        return None;
    }
    let (t, d) = (j.progress.total_bytes.load(Ordering::Relaxed), j.progress.done_bytes.load(Ordering::Relaxed));
    Some(if t > 0 { d as f64 / t as f64 } else { 0.0 })
}

pub fn cancel() {
    if let Some(j) = JOB.lock().unwrap().as_ref() {
        j.progress.stop.store(true, Ordering::SeqCst);
    }
}

/// The last finished report, serialized (the job keeps its copy for repeated reads).
pub fn result_json() -> Option<serde_json::Value> {
    let job = JOB.lock().unwrap();
    let j = job.as_ref()?;
    let r = j.result.lock().unwrap();
    r.as_ref().and_then(|r| serde_json::to_value(r).ok())
}

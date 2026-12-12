//! Jobs that wait for a disk (T9): a copy or move whose source or destination is on an unplugged disk
//! goes into a queue file and runs by itself once that disk (recognised by UUID, not by name) is back.
//! Before running, every source is checked against the fingerprint taken when the job was queued:
//! a changed or missing source turns the job into "needs attention" and nothing is touched.

use crate::index;
use crate::ops::{self, Kind};
use crate::volumes::{self, Volume};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};
use unicode_normalization::UnicodeNormalization;

/// One end of a job: which disk and where on it. `vol` empty = the Mac's own disk (never waited for).
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Default)]
pub struct Loc {
    /// Volume key: UUID, or "name:Назва" when the disk has none (same as the registry).
    pub vol: String,
    /// Disk name, for messages.
    pub volume: String,
    /// Where the disk was mounted when the job was queued.
    pub mount: String,
    /// Path inside the disk ("" = its top). For the Mac's own disk: the full path.
    pub rel: String,
}

impl Loc {
    /// Full path now, if the disk is mounted (possibly somewhere else, e.g. "/Volumes/KINGSTON 1").
    pub fn resolve(&self, vols: &[Volume]) -> Option<PathBuf> {
        if self.vol.is_empty() {
            return Some(PathBuf::from(&self.rel));
        }
        let v = vols.iter().find(|v| v.online && volumes::key(v) == self.vol)?;
        Some(if self.rel.is_empty() { PathBuf::from(&v.path) } else { Path::new(&v.path).join(&self.rel) })
    }
    /// Path as it was when queued (for messages and the sidebar).
    pub fn shown(&self) -> String {
        if self.vol.is_empty() || self.rel.is_empty() {
            if self.vol.is_empty() { self.rel.clone() } else { self.mount.clone() }
        } else {
            Path::new(&self.mount).join(&self.rel).to_string_lossy().into_owned()
        }
    }
    fn online(&self, vols: &[Volume]) -> bool {
        self.vol.is_empty() || vols.iter().any(|v| v.online && volumes::key(v) == self.vol)
    }
}

/// Which disk a path belongs to: the longest mount point that contains it (mounted ones win a tie).
pub fn classify(path: &Path, vols: &[Volume]) -> Loc {
    let best = vols
        .iter()
        .filter(|v| !v.path.is_empty() && path.starts_with(&v.path))
        .max_by_key(|v| (Path::new(&v.path).components().count(), v.online));
    match best {
        Some(v) if v.removable => Loc {
            vol: volumes::key(v),
            volume: v.name.clone(),
            mount: v.path.clone(),
            rel: path.strip_prefix(&v.path).map(|r| r.to_string_lossy().into_owned()).unwrap_or_default(),
        },
        _ => Loc { rel: path.to_string_lossy().into_owned(), ..Loc::default() },
    }
}

/// A source with what it looked like when the job was queued.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Item {
    pub loc: Loc,
    pub name: String,
    pub is_dir: bool,
    /// File: its size; folder: total bytes inside. None = not known (taken from a catalog folder, or accepted on retry).
    #[serde(default)]
    pub size: Option<u64>,
    /// File only: modification time, seconds.
    #[serde(default)]
    pub mtime: Option<i64>,
    /// Folder only: number of files inside.
    #[serde(default)]
    pub files: Option<u64>,
    /// Not in the disk's catalog when queued (catalog older than the file): only "it exists" is checked.
    #[serde(default)]
    pub unknown: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Need {
    pub key: String,
    pub name: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Task {
    pub id: u64,
    /// "copy" or "move".
    pub kind: String,
    pub srcs: Vec<Item>,
    pub dest: Loc,
    /// "waiting", "running" or "attention". Finished jobs leave the queue.
    pub state: String,
    #[serde(default)]
    pub note: String,
    pub created: i64,
    #[serde(default)]
    pub job: u64,
    /// Estimated totals (from fingerprints; folders from a catalog count as 0 bytes).
    pub files: u64,
    pub bytes: u64,
    /// Every removable disk this job touches.
    pub needs: Vec<Need>,
    /// Names of the disks it waits for right now.
    #[serde(default)]
    pub missing: Vec<String>,
}

impl Task {
    fn kind(&self) -> Kind {
        if self.kind == "move" { Kind::Move } else { Kind::Copy }
    }
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct Notice {
    /// The disk whose connection started the batch.
    pub volume: String,
    pub files: u64,
    pub bytes: u64,
    pub copied: bool,
    pub moved: bool,
    /// Jobs of the batch that failed or need attention.
    pub problems: u64,
}

#[derive(Serialize, Clone, Debug)]
pub struct Started {
    pub task: u64,
    pub job: u64,
    pub kind: String,
    pub dest: String,
}

#[derive(Serialize, Debug, Default)]
pub struct Poll {
    pub tasks: Vec<Task>,
    pub started: Vec<Started>,
    pub notices: Vec<Notice>,
}

#[derive(Serialize, Debug)]
pub struct Added {
    /// Sources that can go right now, as a normal job.
    pub now: Vec<String>,
    /// The queued part, if any.
    pub task: Option<Task>,
}

struct Batch {
    open: HashSet<u64>,
    notice: Notice,
}

#[derive(Serialize, Deserialize, Default)]
struct Saved {
    next: u64,
    tasks: Vec<Task>,
}

pub struct Queue {
    file: PathBuf,
    pub tasks: Vec<Task>,
    next: u64,
    batches: Vec<Batch>,
}

fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn name_of(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| p.to_string_lossy().into_owned())
}

use ops::measure_content as measure;

/// Fingerprint of a source that is reachable now.
fn fingerprint(loc: Loc, path: &Path) -> io::Result<Item> {
    let m = fs::symlink_metadata(path)?;
    let name = name_of(path);
    if m.is_dir() {
        let (b, f) = measure(path)?;
        Ok(Item { loc, name, is_dir: true, size: Some(b), mtime: None, files: Some(f), unknown: false })
    } else {
        Ok(Item { loc, name, is_dir: false, size: Some(m.len()), mtime: Some(m.mtime()), files: None, unknown: false })
    }
}

/// What the disk's catalog knows about a path on it (the disk is unplugged).
fn from_catalog(loc: Loc, path: &Path) -> Item {
    let name = name_of(path);
    let want: String = path.to_string_lossy().nfc().collect();
    let leaf: String = name.nfc().collect();
    if let Some(c) = index::catalog(&loc.vol) {
        for (i, n) in c.nodes.iter().enumerate() {
            if n.name == leaf && c.path_of(i as u32).nfc().collect::<String>() == want {
                return if n.is_dir {
                    Item { loc, name, is_dir: true, size: None, mtime: None, files: None, unknown: false }
                } else {
                    Item { loc, name, is_dir: false, size: Some(n.size), mtime: Some(n.mtime), files: None, unknown: false }
                };
            }
        }
    }
    Item { loc, name, is_dir: false, size: None, mtime: None, files: None, unknown: true }
}

/// Is the source still what was queued? Err = why not, in words.
fn check(item: &Item, path: &Path) -> Result<(), String> {
    let Ok(m) = fs::symlink_metadata(path) else { return Err(format!("джерело зникло: «{}»", item.name)) };
    let changed = || Err(format!("джерело змінилося, поки чекало: «{}»", item.name));
    if item.unknown {
        return Ok(());
    }
    if m.is_dir() != item.is_dir {
        return changed();
    }
    if item.is_dir {
        if let (Some(b), Some(f)) = (item.size, item.files) {
            match measure(path) {
                Ok((nb, nf)) if nb == b && nf == f => {}
                Ok(_) => return changed(),
                Err(e) => return Err(format!("джерело не читається: {e}")),
            }
        }
    } else if item.size.is_some_and(|s| s != m.len()) || item.mtime.is_some_and(|t| t != m.mtime()) {
        return changed();
    }
    Ok(())
}

fn needs_of(srcs: &[Item], dest: &Loc) -> Vec<Need> {
    let mut out: Vec<Need> = Vec::new();
    for l in srcs.iter().map(|s| &s.loc).chain(std::iter::once(dest)) {
        if !l.vol.is_empty() && !out.iter().any(|n| n.key == l.vol) {
            out.push(Need { key: l.vol.clone(), name: l.volume.clone() });
        }
    }
    out
}

fn missing_of(needs: &[Need], vols: &[Volume]) -> Vec<String> {
    needs.iter().filter(|n| !vols.iter().any(|v| v.online && volumes::key(v) == n.key)).map(|n| n.name.clone()).collect()
}

impl Queue {
    /// Reads the queue file. Jobs that were running when Rustlift quit need attention now.
    pub fn open(file: &Path) -> Queue {
        let saved: Saved = fs::read(file).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        let mut q = Queue { file: file.to_path_buf(), tasks: saved.tasks, next: saved.next.max(1), batches: Vec::new() };
        let mut changed = false;
        for t in &mut q.tasks {
            if t.state == "running" {
                t.state = "attention".into();
                t.note = "перервано: Rustlift закрили під час копіювання. Перевір ціль і натисни «Повторити»".into();
                t.job = 0;
                changed = true;
            }
        }
        if changed {
            let _ = q.save();
        }
        q
    }

    pub fn save(&self) -> io::Result<()> {
        if let Some(d) = self.file.parent() {
            fs::create_dir_all(d)?;
        }
        let tmp = self.file.with_extension("json.tmp");
        let s = Saved { next: self.next, tasks: self.tasks.clone() };
        fs::write(&tmp, serde_json::to_vec_pretty(&s)?)?;
        fs::rename(tmp, &self.file)
    }

    /// Splits a transfer: what can run now and what has to wait for a disk.
    /// `vols` is the registry: mounted disks plus remembered unplugged ones.
    pub fn add(&mut self, kind: Kind, srcs: &[PathBuf], dest: &Path, vols: &[Volume]) -> io::Result<Added> {
        let dloc = classify(dest, vols);
        let dest_on = dloc.online(vols);
        let mut now = Vec::new();
        let mut items = Vec::new();
        for s in srcs {
            let loc = classify(s, vols);
            if loc.online(vols) {
                if dest_on {
                    now.push(s.to_string_lossy().into_owned());
                } else {
                    match fingerprint(loc, s) {
                        Ok(i) => items.push(i),
                        // Missing on a mounted disk: let the normal job report it.
                        Err(_) => now.push(s.to_string_lossy().into_owned()),
                    }
                }
            } else {
                items.push(from_catalog(loc, s));
            }
        }
        if items.is_empty() {
            return Ok(Added { now, task: None });
        }
        let needs = needs_of(&items, &dloc);
        let t = Task {
            id: self.next,
            kind: if kind == Kind::Move { "move" } else { "copy" }.into(),
            files: items.iter().map(|i| if i.is_dir { i.files.unwrap_or(0) } else { 1 }).sum(),
            bytes: items.iter().map(|i| i.size.unwrap_or(0)).sum(),
            missing: missing_of(&needs, vols),
            needs,
            srcs: items,
            dest: dloc,
            state: "waiting".into(),
            note: String::new(),
            created: unix_now(),
            job: 0,
        };
        self.next += 1;
        self.tasks.push(t.clone());
        self.save()?;
        Ok(Added { now, task: Some(t) })
    }

    /// Advances the queue for the disks mounted now: finishes running jobs, starts jobs whose disks are all here.
    pub fn poll(&mut self, vols: &[Volume]) -> Poll {
        let mut out = Poll::default();
        let mut changed = false;
        // 1. Running jobs.
        let mut finished: Vec<(u64, bool, u64, u64)> = Vec::new(); // (task id, ok, files, bytes)
        for t in &mut self.tasks {
            if t.state != "running" {
                continue;
            }
            let Some(job) = ops::get_job(t.job) else {
                t.state = "attention".into();
                t.note = "завдання загубилося; перевір ціль і натисни «Повторити»".into();
                finished.push((t.id, false, 0, 0));
                changed = true;
                continue;
            };
            let s = job.status();
            match s.state {
                "done" => finished.push((t.id, true, s.done_files, s.done_bytes)),
                "failed" | "cancelled" => {
                    t.state = "attention".into();
                    t.note = format!("не вдалося: {}", s.error.unwrap_or_else(|| "скасовано".into()));
                    finished.push((t.id, false, s.done_files, s.done_bytes));
                }
                _ => {}
            }
        }
        for (id, ok, files, bytes) in &finished {
            if *ok {
                self.tasks.retain(|t| t.id != *id);
            }
            changed = true;
            for b in &mut self.batches {
                if b.open.remove(id) {
                    b.notice.files += files;
                    b.notice.bytes += bytes;
                    if !ok {
                        b.notice.problems += 1;
                    }
                }
            }
        }
        // 2. Waiting jobs whose disks are all here. Jobs started in one poll for the same disk make one batch.
        let mut fresh: HashMap<String, usize> = HashMap::new();
        for t in &mut self.tasks {
            if t.state != "waiting" {
                continue;
            }
            let missing = missing_of(&t.needs, vols);
            if !missing.is_empty() {
                if missing != t.missing {
                    t.missing = missing;
                    changed = true;
                }
                continue;
            }
            changed = true;
            let trigger = if t.missing.is_empty() { t.needs.iter().map(|n| n.name.clone()).collect::<Vec<_>>() } else { t.missing.clone() }.join(", ");
            t.missing.clear();
            let batch = *fresh.entry(trigger.clone()).or_insert_with(|| {
                self.batches.push(Batch {
                    open: HashSet::new(),
                    notice: Notice { volume: trigger.clone(), files: 0, bytes: 0, copied: false, moved: false, problems: 0 },
                });
                self.batches.len() - 1
            });
            let b = &mut self.batches[batch];
            match Self::launch(t, vols) {
                Ok(job) => {
                    t.state = "running".into();
                    t.note.clear();
                    t.job = job;
                    b.open.insert(t.id);
                    if t.kind() == Kind::Move { b.notice.moved = true } else { b.notice.copied = true }
                    out.started.push(Started {
                        task: t.id,
                        job,
                        kind: t.kind.clone(),
                        dest: t.dest.resolve(vols).map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(),
                    });
                }
                Err(why) => {
                    t.state = "attention".into();
                    t.note = why;
                    b.notice.problems += 1;
                }
            }
        }
        // 3. Batches that are complete.
        let mut keep = Vec::new();
        for b in self.batches.drain(..) {
            if b.open.is_empty() {
                out.notices.push(b.notice);
            } else {
                keep.push(b);
            }
        }
        self.batches = keep;
        if changed {
            let _ = self.save();
        }
        out.tasks = self.tasks.clone();
        out
    }

    /// Checks every source, makes the destination folder if needed, starts the job.
    fn launch(t: &Task, vols: &[Volume]) -> Result<u64, String> {
        let dest = t.dest.resolve(vols).ok_or("диск цілі не підключено")?;
        let mut srcs = Vec::new();
        for i in &t.srcs {
            let p = i.loc.resolve(vols).ok_or_else(|| format!("диск {} не підключено", i.loc.volume))?;
            check(i, &p)?;
            srcs.push(p);
        }
        if !dest.is_dir() {
            if dest.exists() {
                return Err(format!("ціль не тека: {}", dest.display()));
            }
            fs::create_dir_all(&dest).map_err(|e| format!("не вдалося створити теку цілі: {e}"))?;
        }
        Ok(ops::start_job(t.kind(), srcs, dest))
    }

    /// Removes a job from the queue (a running copy is stopped). Files are not touched.
    pub fn cancel(&mut self, id: u64) -> io::Result<bool> {
        let Some(i) = self.tasks.iter().position(|t| t.id == id) else { return Ok(false) };
        let t = self.tasks.remove(i);
        if t.state == "running" {
            ops::cancel_job(t.job);
        }
        for b in &mut self.batches {
            b.open.remove(&id);
        }
        self.save()?;
        Ok(true)
    }

    /// Attention → waiting again, accepting the sources as they are now.
    pub fn retry(&mut self, id: u64, vols: &[Volume]) -> Result<Task, String> {
        let t = self.tasks.iter_mut().find(|t| t.id == id).ok_or("такого завдання нема")?;
        if t.state == "running" {
            return Err("завдання вже йде".into());
        }
        for i in &mut t.srcs {
            match i.loc.resolve(vols).filter(|p| p.exists()) {
                Some(p) => {
                    if let Ok(f) = fingerprint(i.loc.clone(), &p) {
                        *i = f;
                    }
                }
                None => {
                    i.size = None;
                    i.mtime = None;
                    i.files = None;
                    i.unknown = true;
                }
            }
        }
        t.state = "waiting".into();
        t.note.clear();
        t.missing = missing_of(&t.needs, vols);
        let t = t.clone();
        self.save().map_err(|e| e.to_string())?;
        Ok(t)
    }

    /// New destination folder (on any disk, plugged or not).
    pub fn retarget(&mut self, id: u64, dest: &Path, vols: &[Volume]) -> Result<Task, String> {
        let t = self.tasks.iter_mut().find(|t| t.id == id).ok_or("такого завдання нема")?;
        if t.state == "running" {
            return Err("завдання вже йде".into());
        }
        t.dest = classify(dest, vols);
        t.needs = needs_of(&t.srcs, &t.dest);
        t.missing = missing_of(&t.needs, vols);
        if t.state == "attention" && t.note.contains("цілі") {
            t.state = "waiting".into();
            t.note.clear();
        }
        let t = t.clone();
        self.save().map_err(|e| e.to_string())?;
        Ok(t)
    }
}

// MARK: one queue for the C ABI

fn global() -> &'static Mutex<Option<Queue>> {
    static Q: OnceLock<Mutex<Option<Queue>>> = OnceLock::new();
    Q.get_or_init(|| Mutex::new(None))
}

pub fn open_global(file: &Path) -> Vec<Task> {
    let q = Queue::open(file);
    let t = q.tasks.clone();
    *global().lock().unwrap() = Some(q);
    t
}

pub fn with<T>(f: impl FnOnce(&mut Queue) -> Result<T, String>) -> Result<T, String> {
    let mut g = global().lock().unwrap();
    let q = g.as_mut().ok_or("черга ще не відкрита")?;
    f(q)
}

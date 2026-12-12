//! File operations: copy and move as background jobs, mkdir, rename.
//! Nothing is ever overwritten: a taken name becomes "name 2", "name 3", ...

use serde::Serialize;
use std::collections::HashMap;
use std::ffi::CString;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;

const CHUNK: usize = 8 * 1024 * 1024;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Copy,
    Move,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum State {
    Scanning = 0,
    Running = 1,
    Done = 2,
    Failed = 3,
    Cancelled = 4,
}

#[derive(Default)]
pub struct Job {
    pub total_bytes: AtomicU64,
    pub done_bytes: AtomicU64,
    pub total_files: AtomicU64,
    pub done_files: AtomicU64,
    state: AtomicU8,
    cancel: AtomicBool,
    error: Mutex<Option<String>>,
    /// (source, destination) for every top-level item, used for undo.
    pairs: Mutex<Vec<(String, String)>>,
    /// Items being worked on right now with their progress 0…1 (conversion jobs, T14).
    current: Mutex<Vec<ItemProgress>>,
    /// Paths the job reads or writes (sources and destination), so «Безпечно вийняти» (T12) knows which disk it uses.
    touches: Mutex<Vec<String>>,
    /// What the job does, for people: «копіювання», «перетворення»…
    label: Mutex<String>,
    /// Every file of a copy / move with how far it is, for the list under the status line.
    files: Mutex<Vec<JobFile>>,
    /// Source path → its place in `files`.
    places: Mutex<HashMap<PathBuf, usize>>,
    paused: AtomicBool,
    /// Standing in the queue behind a job that uses the same disk.
    waiting: AtomicBool,
    /// External disks (device ids) the job copies from or to: jobs that share one go one after another.
    lanes: Mutex<Vec<u64>>,
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct JobFile {
    /// Path from the copied item's parent: «Тека/кліп.mov».
    pub name: String,
    pub size: u64,
    pub done: u64,
    pub finished: bool,
}

#[derive(Serialize, Clone, Debug, PartialEq)]
pub struct ItemProgress {
    pub path: String,
    pub frac: f64,
}

#[derive(Serialize)]
pub struct JobStatus {
    pub state: &'static str,
    pub total_bytes: u64,
    pub done_bytes: u64,
    pub total_files: u64,
    pub done_files: u64,
    pub error: Option<String>,
    pub pairs: Vec<(String, String)>,
    pub current: Vec<ItemProgress>,
    pub paused: bool,
    pub waiting: bool,
    /// Place in the queue (0 first); jobs outside the queue are 0.
    pub pos: usize,
}

impl Job {
    fn state(&self) -> State {
        match self.state.load(Ordering::Acquire) {
            0 => State::Scanning,
            1 => State::Running,
            2 => State::Done,
            3 => State::Failed,
            _ => State::Cancelled,
        }
    }
    fn set_state(&self, s: State) {
        self.state.store(s as u8, Ordering::Release);
    }
    fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }
    pub fn status(&self) -> JobStatus {
        JobStatus {
            state: match self.state() {
                State::Scanning => "scanning",
                State::Running => "running",
                State::Done => "done",
                State::Failed => "failed",
                State::Cancelled => "cancelled",
            },
            total_bytes: self.total_bytes.load(Ordering::Relaxed),
            done_bytes: self.done_bytes.load(Ordering::Relaxed),
            total_files: self.total_files.load(Ordering::Relaxed),
            done_files: self.done_files.load(Ordering::Relaxed),
            error: self.error.lock().unwrap().clone(),
            pairs: self.pairs.lock().unwrap().clone(),
            current: self.current.lock().unwrap().clone(),
            paused: self.paused.load(Ordering::Relaxed),
            waiting: self.waiting.load(Ordering::Relaxed),
            pos: queue().lock().unwrap().iter().position(|j| std::ptr::eq(Arc::as_ptr(j), self)).unwrap_or(0),
        }
    }
    pub fn files(&self) -> Vec<JobFile> {
        self.files.lock().unwrap().clone()
    }
    fn list(&self, src: &Path, name: String, size: u64) {
        let mut files = self.files.lock().unwrap();
        self.places.lock().unwrap().insert(src.to_path_buf(), files.len());
        files.push(JobFile { name, size, done: 0, finished: false });
    }
    /// Adds `bytes` to one listed file; `finished` marks it as there.
    fn mark(&self, src: &Path, bytes: u64, finished: bool) {
        let Some(i) = self.places.lock().unwrap().get(src).copied() else { return };
        let f = &mut self.files.lock().unwrap()[i];
        f.done += bytes;
        f.finished |= finished;
    }
    pub fn is_cancelled(&self) -> bool {
        self.cancelled()
    }
    pub fn push_pair(&self, src: &Path, dest: &Path) {
        self.pairs.lock().unwrap().push((src.to_string_lossy().into_owned(), dest.to_string_lossy().into_owned()));
    }
    /// Sets (or with `None` clears) the progress of one item being worked on.
    pub fn set_item(&self, path: &Path, frac: Option<f64>) {
        let key = path.to_string_lossy();
        let mut cur = self.current.lock().unwrap();
        cur.retain(|c| c.path != key);
        if let Some(f) = frac {
            cur.push(ItemProgress { path: key.into_owned(), frac: f.clamp(0.0, 1.0) });
        }
    }
    /// Remembers what the job works on: `label` for people, `paths` to tell which disks it uses (T12).
    pub fn describe(&self, label: &str, paths: impl IntoIterator<Item = impl AsRef<Path>>) {
        *self.label.lock().unwrap() = label.to_string();
        self.touches.lock().unwrap().extend(paths.into_iter().map(|p| p.as_ref().to_string_lossy().into_owned()));
    }
    /// Still working (not done, failed or cancelled).
    pub fn active(&self) -> bool {
        matches!(self.state(), State::Scanning | State::Running)
    }
    /// Progress 0…1 by bytes, or by files when sizes are unknown.
    pub fn fraction(&self) -> f64 {
        let (tb, db) = (self.total_bytes.load(Ordering::Relaxed), self.done_bytes.load(Ordering::Relaxed));
        let (tf, df) = (self.total_files.load(Ordering::Relaxed), self.done_files.load(Ordering::Relaxed));
        if tb > 0 { db as f64 / tb as f64 } else if tf > 0 { df as f64 / tf as f64 } else { 0.0 }
    }
    /// Marks the job as running (after the caller has filled the totals).
    pub fn begin(&self) {
        self.set_state(State::Running);
    }
    /// Final state of a job run by someone other than `start_job` (conversion, T14).
    pub fn finish(&self, r: Result<(), String>) {
        self.current.lock().unwrap().clear();
        match r {
            Ok(()) => self.set_state(if self.cancelled() { State::Cancelled } else { State::Done }),
            Err(e) => {
                *self.error.lock().unwrap() = Some(e);
                self.set_state(if self.cancelled() { State::Cancelled } else { State::Failed });
            }
        }
    }
}

fn jobs() -> &'static Mutex<HashMap<u64, Arc<Job>>> {
    static JOBS: OnceLock<Mutex<HashMap<u64, Arc<Job>>>> = OnceLock::new();
    JOBS.get_or_init(|| Mutex::new(HashMap::new()))
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

pub fn get_job(id: u64) -> Option<Arc<Job>> {
    jobs().lock().unwrap().get(&id).cloned()
}

/// Running jobs that read or write anything under `mount` (a disk's mount point): `(id, label, fraction)`.
pub fn jobs_on(mount: &Path) -> Vec<(u64, String, f64)> {
    let mut out: Vec<(u64, String, f64)> = jobs()
        .lock()
        .unwrap()
        .iter()
        .filter(|(_, j)| j.active() && j.touches.lock().unwrap().iter().any(|p| Path::new(p).starts_with(mount)))
        .map(|(id, j)| (*id, j.label.lock().unwrap().clone(), j.fraction()))
        .collect();
    out.sort_by_key(|j| j.0);
    out
}

/// Copies and moves in the order they go; the person can change it.
fn queue() -> &'static Mutex<Vec<Arc<Job>>> {
    static QUEUE: OnceLock<Mutex<Vec<Arc<Job>>>> = OnceLock::new();
    QUEUE.get_or_init(|| Mutex::new(Vec::new()))
}

/// The external disks a copy or move will really read or write. The Mac's own disk is fast and never makes a queue;
/// a move within one disk is a rename and takes no time.
fn lanes(kind: Kind, srcs: &[PathBuf], dest_dir: &Path) -> Vec<u64> {
    let dev = |p: &Path| fs::symlink_metadata(p).map(|m| m.dev()).ok();
    let own = [dev(Path::new("/")), dev(Path::new("/System/Volumes/Data"))];
    let Some(to) = dev(dest_dir) else { return Vec::new() };
    let mut out = Vec::new();
    for from in srcs.iter().filter_map(|s| dev(s)) {
        if kind == Kind::Copy || from != to {
            out.extend([from, to]);
        }
    }
    out.retain(|d| !own.contains(&Some(*d)));
    out.sort_unstable();
    out.dedup();
    out
}

/// Whether a job higher in the queue, working and not paused, holds one of this job's disks.
fn blocked(job: &Job) -> bool {
    let q = queue().lock().unwrap();
    let Some(me) = q.iter().position(|j| std::ptr::eq(Arc::as_ptr(j), job)) else { return false };
    let mine = job.lanes.lock().unwrap().clone();
    q[..me].iter().any(|j| j.active() && !j.paused.load(Ordering::Relaxed) && j.lanes.lock().unwrap().iter().any(|d| mine.contains(d)))
}

/// Holds the job while it is paused or has to wait its turn. Called between files and between chunks, so pausing and
/// reordering act at once, in the middle of a big file too.
fn gate(job: &Job) {
    while !job.cancelled() {
        let paused = job.paused.load(Ordering::Relaxed);
        let waits = !paused && blocked(job);
        job.waiting.store(waits, Ordering::Relaxed);
        if !paused && !waits {
            return;
        }
        thread::sleep(std::time::Duration::from_millis(100));
    }
    job.waiting.store(false, Ordering::Relaxed);
}

pub fn pause_job(id: u64, paused: bool) {
    if let Some(j) = get_job(id) {
        j.paused.store(paused, Ordering::Relaxed);
    }
}

/// Moves a job one place up or down among the unfinished ones.
pub fn move_job(id: u64, up: bool) {
    let Some(job) = get_job(id) else { return };
    let mut q = queue().lock().unwrap();
    q.retain(|j| j.active());
    let Some(i) = q.iter().position(|j| Arc::ptr_eq(j, &job)) else { return };
    let to = if up { i.saturating_sub(1) } else { (i + 1).min(q.len() - 1) };
    q.swap(i, to);
}

pub fn cancel_job(id: u64) {
    if let Some(j) = get_job(id) {
        j.cancel.store(true, Ordering::Relaxed);
    }
}

/// A new job in the shared registry: its status and cancel go through `rl_job_status` / `rl_job_cancel`.
pub fn register_job() -> (u64, Arc<Job>) {
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let job = Arc::new(Job::default());
    jobs().lock().unwrap().insert(id, job.clone());
    (id, job)
}

/// Starts a copy or move of `srcs` into `dest_dir` on a background thread.
pub fn start_job(kind: Kind, srcs: Vec<PathBuf>, dest_dir: PathBuf) -> u64 {
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let job = Arc::new(Job::default());
    job.describe(if kind == Kind::Move { "перенесення" } else { "копіювання" }, srcs.iter().chain(std::iter::once(&dest_dir)));
    jobs().lock().unwrap().insert(id, job.clone());
    *job.lanes.lock().unwrap() = lanes(kind, &srcs, &dest_dir);
    {
        let mut q = queue().lock().unwrap();
        q.retain(|j| j.active());
        q.push(job.clone());
    }
    thread::spawn(move || {
        let result = run_job(&job, kind, &srcs, &dest_dir);
        match result {
            Ok(()) => job.set_state(if job.cancelled() { State::Cancelled } else { State::Done }),
            Err(e) => {
                *job.error.lock().unwrap() = Some(e.to_string());
                job.set_state(if job.cancelled() { State::Cancelled } else { State::Failed });
            }
        }
    });
    id
}

/// Runs a job on the calling thread (used by tests and the job thread).
pub fn run_job(job: &Job, kind: Kind, srcs: &[PathBuf], dest_dir: &Path) -> io::Result<()> {
    job.set_state(State::Scanning);
    let dest_dev = fs::metadata(dest_dir)?.dev();
    // Same-disk moves are a rename: no bytes to count.
    let needs_copy: Vec<bool> = srcs
        .iter()
        .map(|s| kind == Kind::Copy || fs::symlink_metadata(s).map(|m| m.dev() != dest_dev).unwrap_or(true))
        .collect();
    for (src, copy) in srcs.iter().zip(&needs_copy) {
        let base = src.parent().unwrap_or(Path::new("/"));
        let (bytes, files) = if *copy {
            plan(job, src, base)?
        } else {
            job.list(src, src.strip_prefix(base).unwrap_or(src).to_string_lossy().into_owned(), 0);
            (0, 1)
        };
        job.total_bytes.fetch_add(bytes, Ordering::Relaxed);
        job.total_files.fetch_add(files, Ordering::Relaxed);
    }
    job.set_state(State::Running);
    for (src, copy) in srcs.iter().zip(needs_copy) {
        if job.cancelled() {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "скасовано"));
        }
        let name = src.file_name().ok_or_else(|| io::Error::other("шлях без назви"))?;
        if dest_dir.starts_with(src) {
            return Err(io::Error::other("не можна скопіювати теку саму в себе"));
        }
        let dest = unique_path(&dest_dir.join(name));
        if copy {
            copy_tree(job, src, &dest)?;
            if kind == Kind::Move {
                // The original goes only after the whole copy matches it (bytes and file count).
                let (a, b) = (measure_content(src)?, measure_content(&dest)?);
                if a != b {
                    return Err(io::Error::other(format!(
                        "звірка не зійшлася, оригінал лишився: {} ({} файлів, {} байтів замість {} і {})",
                        dest.display(), b.1, b.0, a.1, a.0
                    )));
                }
                remove_tree(src)?;
            }
        } else {
            fs::rename(src, &dest)?;
            job.mark(src, 0, true);
            job.done_files.fetch_add(1, Ordering::Relaxed);
        }
        job.pairs.lock().unwrap().push((src.to_string_lossy().into_owned(), dest.to_string_lossy().into_owned()));
    }
    Ok(())
}

/// Counts bytes and files like a plain walk, and lists every file `copy_tree` is going to copy.
fn plan(job: &Job, p: &Path, base: &Path) -> io::Result<(u64, u64)> {
    let m = fs::symlink_metadata(p)?;
    if m.is_dir() {
        let (mut b, mut f) = (0, 0);
        for n in names(p)? {
            if twin(p, &n) {
                continue;
            }
            let (eb, ef) = plan(job, &p.join(n), base)?;
            b += eb;
            f += ef;
        }
        Ok((b, f))
    } else {
        job.list(p, p.strip_prefix(base).unwrap_or(p).to_string_lossy().into_owned(), m.len());
        Ok((m.len(), 1))
    }
}

/// A folder's entries in the order a person reads them (2 before 10): they are listed and copied in it.
fn names(dir: &Path) -> io::Result<Vec<std::ffi::OsString>> {
    let mut out = fs::read_dir(dir)?.map(|e| e.map(|e| e.file_name())).collect::<io::Result<Vec<_>>>()?;
    out.sort_by(|a, b| crate::list::natural_cmp(&a.to_string_lossy(), &b.to_string_lossy()));
    Ok(out)
}

/// `._name` next to `name` is exFAT/FAT bookkeeping for extended attributes, not a file of its own.
fn twin(dir: &Path, name: &std::ffi::OsStr) -> bool {
    name.to_str().and_then(|s| s.strip_prefix("._")).is_some_and(|real| dir.join(real).exists())
}

/// (bytes, files) of what a person sees: skips macOS bookkeeping (`._*` AppleDouble files that exFAT/FAT disks
/// grow for extended attributes, `.DS_Store`), which appear and change on their own.
pub fn measure_content(p: &Path) -> io::Result<(u64, u64)> {
    let m = fs::symlink_metadata(p)?;
    if m.is_dir() {
        let (mut b, mut f) = (0, 0);
        for e in fs::read_dir(p)? {
            let e = e?;
            let n = e.file_name();
            let n = n.to_string_lossy();
            if n.starts_with("._") || n == ".DS_Store" {
                continue;
            }
            let (eb, ef) = measure_content(&e.path())?;
            b += eb;
            f += ef;
        }
        Ok((b, f))
    } else {
        Ok((m.len(), 1))
    }
}

fn copy_tree(job: &Job, src: &Path, dest: &Path) -> io::Result<()> {
    gate(job);
    if job.cancelled() {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "скасовано"));
    }
    let m = fs::symlink_metadata(src)?;
    if m.file_type().is_symlink() {
        std::os::unix::fs::symlink(fs::read_link(src)?, dest)?;
        job.mark(src, 0, true);
        job.done_files.fetch_add(1, Ordering::Relaxed);
    } else if m.is_dir() {
        fs::create_dir(dest)?;
        for n in names(src)? {
            if twin(src, &n) {
                continue;
            }
            copy_tree(job, &src.join(&n), &dest.join(&n))?;
        }
        fs::set_permissions(dest, m.permissions())?;
    } else {
        copy_file(job, src, dest, &m)?;
        job.done_files.fetch_add(1, Ordering::Relaxed);
    }
    Ok(())
}

/// Clone on APFS when possible (instant), otherwise a chunked copy with progress.
/// Either way the result's size is checked against the source.
fn copy_file(job: &Job, src: &Path, dest: &Path, m: &fs::Metadata) -> io::Result<()> {
    if try_clone(src, dest) {
        job.done_bytes.fetch_add(m.len(), Ordering::Relaxed);
        job.mark(src, m.len(), false);
    } else {
        let mut r = File::open(src)?;
        let mut w = File::create(dest)?;
        let mut buf = vec![0u8; CHUNK];
        loop {
            gate(job);
            if job.cancelled() {
                drop(w);
                let _ = fs::remove_file(dest);
                return Err(io::Error::new(io::ErrorKind::Interrupted, "скасовано"));
            }
            let n = r.read(&mut buf)?;
            if n == 0 {
                break;
            }
            w.write_all(&buf[..n])?;
            job.done_bytes.fetch_add(n as u64, Ordering::Relaxed);
            job.mark(src, n as u64, false);
        }
        w.sync_all()?;
        w.set_permissions(m.permissions())?;
        if let Ok(t) = m.modified() {
            let _ = w.set_modified(t);
        }
    }
    let got = fs::metadata(dest)?.len();
    if got != m.len() {
        return Err(io::Error::other(format!(
            "розмір не збігся: {} ({} замість {})",
            dest.display(),
            got,
            m.len()
        )));
    }
    job.mark(src, 0, true);
    Ok(())
}

fn try_clone(src: &Path, dest: &Path) -> bool {
    let (Ok(s), Ok(d)) = (CString::new(src.as_os_str().as_bytes()), CString::new(dest.as_os_str().as_bytes())) else {
        return false;
    };
    // SAFETY: both pointers are valid NUL-terminated strings for the duration of the call.
    unsafe { libc::clonefile(s.as_ptr(), d.as_ptr(), 0) == 0 }
}

fn remove_tree(p: &Path) -> io::Result<()> {
    if fs::symlink_metadata(p)?.is_dir() { fs::remove_dir_all(p) } else { fs::remove_file(p) }
}

/// "a.mov" taken → "a 2.mov"; "Тека" taken → "Тека 2".
pub fn unique_path(p: &Path) -> PathBuf {
    if fs::symlink_metadata(p).is_err() {
        return p.to_path_buf();
    }
    let parent = p.parent().unwrap_or(Path::new("/"));
    let is_dir = p.is_dir();
    let name = p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let (stem, ext) = match (is_dir, name.rfind('.')) {
        (false, Some(i)) if i > 0 => (name[..i].to_string(), name[i..].to_string()),
        _ => (name.clone(), String::new()),
    };
    (2..)
        .map(|n| parent.join(format!("{stem} {n}{ext}")))
        .find(|c| fs::symlink_metadata(c).is_err())
        .expect("infinite range")
}

pub fn make_dir(dir: &Path, name: &str) -> io::Result<PathBuf> {
    check_name(name)?;
    let p = unique_path(&dir.join(name));
    fs::create_dir(&p)?;
    Ok(p)
}

pub fn rename(path: &Path, new_name: &str) -> io::Result<PathBuf> {
    check_name(new_name)?;
    let parent = path.parent().ok_or_else(|| io::Error::other("шлях без теки"))?;
    let target = parent.join(new_name);
    // Case-only or normalization-only change of the same file: rename in place.
    let same = fs::symlink_metadata(&target).ok().zip(fs::symlink_metadata(path).ok()).is_some_and(|(a, b)| {
        a.ino() == b.ino() && a.dev() == b.dev()
    });
    let dest = if same { target } else { unique_path(&target) };
    fs::rename(path, &dest)?;
    Ok(dest)
}

fn check_name(name: &str) -> io::Result<()> {
    if name.is_empty() || name == "." || name == ".." || name.contains('/') || name.contains('\0') {
        return Err(io::Error::other("недопустима назва"));
    }
    Ok(())
}

#[cfg(test)]
mod file_list_tests {
    use super::*;

    #[test]
    fn a_copy_lists_every_file_and_ends_with_all_there() {
        let root = std::env::temp_dir().join(format!("rl-files-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("Тека/глибше")).unwrap();
        fs::create_dir_all(root.join("куди")).unwrap();
        fs::write(root.join("Тека/а.txt"), b"12345").unwrap();
        fs::write(root.join("Тека/._а.txt"), b"x").unwrap();
        fs::write(root.join("Тека/глибше/б.txt"), b"12").unwrap();
        let job = Job::default();
        let r = run_job(&job, Kind::Copy, &[root.join("Тека")], &root.join("куди"));
        let mut files = job.files();
        let total = job.total_files.load(Ordering::Relaxed);
        let _ = fs::remove_dir_all(&root);
        r.unwrap();
        files.sort_by(|a, b| a.name.cmp(&b.name));
        let got: Vec<_> = files.iter().map(|f| (f.name.as_str(), f.size, f.done, f.finished)).collect();
        assert_eq!(got, [("Тека/а.txt", 5, 5, true), ("Тека/глибше/б.txt", 2, 2, true)]);
        assert_eq!(total, 2);
    }
}

#[cfg(test)]
mod queue_tests {
    use super::*;

    #[test]
    fn one_disk_goes_one_job_at_a_time_and_pause_or_reorder_changes_who() {
        let (a_id, a) = register_job();
        let (b_id, b) = register_job();
        for j in [&a, &b] {
            *j.lanes.lock().unwrap() = vec![u64::MAX];
            queue().lock().unwrap().push(j.clone());
        }
        assert!(!blocked(&a) && blocked(&b));
        pause_job(a_id, true);
        assert!(!blocked(&b), "a paused job lets the next one go");
        pause_job(a_id, false);
        move_job(b_id, true);
        assert!(blocked(&a) && !blocked(&b), "moved up goes first");
        assert_eq!((a.status().pos > b.status().pos, b.status().paused), (true, false));
        b.set_state(State::Done);
        assert!(!blocked(&a));
        a.set_state(State::Done);
    }
}

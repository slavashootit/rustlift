//! T26 — розвантаження картки камери: only clips (video flat into the chosen folder, photos into its «фото»),
//! every file hashed while read from the card (xxHash64) and hashed again re-read from the destination
//! (`F_NOCACHE`, past the macOS cache). A history remembers what went where, so the same card a second time
//! copies only what is new. The card is only ever read: nothing on it is written, removed or formatted.

use crate::ops::{self, Job};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, File, FileTimes};
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use unicode_normalization::UnicodeNormalization;

const CHUNK: usize = 8 * 1024 * 1024;
/// Photos go into this subfolder of the chosen folder (the user, 2026-12-06).
pub const PHOTO_DIR: &str = "фото";

// ───────────────────────── xxHash64 ─────────────────────────

const P1: u64 = 0x9E37_79B1_85EB_CA87;
const P2: u64 = 0xC2B2_AE3D_27D4_EB4F;
const P3: u64 = 0x1656_67B1_9E37_79F9;
const P4: u64 = 0x85EB_CA77_C2B2_AE63;
const P5: u64 = 0x27D4_EB2F_1656_67C5;

fn round(acc: u64, input: u64) -> u64 {
    acc.wrapping_add(input.wrapping_mul(P2)).rotate_left(31).wrapping_mul(P1)
}
fn merge(acc: u64, val: u64) -> u64 {
    (acc ^ round(0, val)).wrapping_mul(P1).wrapping_add(P4)
}
fn u64le(b: &[u8]) -> u64 {
    u64::from_le_bytes(b[..8].try_into().unwrap())
}

/// Streaming xxHash64 (seed 0), the hash camera offload tools use (ShotPut, Hedge, Silverstack).
pub struct Xxh64 {
    v: [u64; 4],
    buf: [u8; 32],
    buf_len: usize,
    total: u64,
}

impl Default for Xxh64 {
    fn default() -> Self {
        Xxh64 { v: [P1.wrapping_add(P2), P2, 0, 0u64.wrapping_sub(P1)], buf: [0; 32], buf_len: 0, total: 0 }
    }
}

impl Xxh64 {
    pub fn update(&mut self, mut data: &[u8]) {
        self.total += data.len() as u64;
        if self.buf_len > 0 {
            let take = (32 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len < 32 {
                return;
            }
            let b = self.buf;
            self.stripe(&b);
            self.buf_len = 0;
        }
        while data.len() >= 32 {
            self.stripe(&data[..32]);
            data = &data[32..];
        }
        self.buf[..data.len()].copy_from_slice(data);
        self.buf_len = data.len();
    }
    fn stripe(&mut self, s: &[u8]) {
        for i in 0..4 {
            self.v[i] = round(self.v[i], u64le(&s[i * 8..]));
        }
    }
    pub fn digest(&self) -> u64 {
        let mut h = if self.total >= 32 {
            let [a, b, c, d] = self.v;
            let mut h = a.rotate_left(1).wrapping_add(b.rotate_left(7)).wrapping_add(c.rotate_left(12)).wrapping_add(d.rotate_left(18));
            for x in self.v {
                h = merge(h, x);
            }
            h
        } else {
            P5
        };
        h = h.wrapping_add(self.total);
        let mut rest = &self.buf[..self.buf_len];
        while rest.len() >= 8 {
            h ^= round(0, u64le(rest));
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
    let mut x = Xxh64::default();
    x.update(data);
    x.digest()
}

fn hex(h: u64) -> String {
    format!("{h:016x}")
}

/// Opens for reading past the macOS file cache: a re-read really comes from the disk, and 100 GB of footage
/// does not push everything else out of memory.
fn open_nocache(p: &Path) -> io::Result<File> {
    let f = File::open(p)?;
    // SAFETY: plain fcntl on an fd we own.
    unsafe { libc::fcntl(f.as_raw_fd(), libc::F_NOCACHE, 1) };
    Ok(f)
}

/// Hash of a whole file read from the disk; `progress` gets the bytes as they go.
fn hash_file(p: &Path, job: Option<&Job>, mut progress: impl FnMut(u64)) -> io::Result<u64> {
    let mut f = open_nocache(p)?;
    let mut x = Xxh64::default();
    let mut buf = vec![0u8; CHUNK];
    loop {
        if job.is_some_and(|j| j.is_cancelled()) {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "скасовано"));
        }
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        x.update(&buf[..n]);
        progress(n as u64);
    }
    Ok(x.digest())
}

// ───────────────────────── what is a clip ─────────────────────────

const VIDEO: &[&str] = &["mp4", "mov", "mxf", "mts", "m2ts", "avi", "braw", "r3d", "crm", "insv"];
const PHOTO: &[&str] = &[
    "jpg", "jpeg", "heic", "heif", "png", "arw", "sr2", "cr2", "cr3", "nef", "nrw", "raf", "orf", "rw2", "dng", "gpr", "insp",
];
/// Camera folders that hold only thumbnails, proxies and bookkeeping.
const SERVICE_DIRS: &[&str] = &["thmbnl", "sub", "general", "misc", "thm", "proxy", "cache"];

/// `Some(true)` photo, `Some(false)` video, `None` not a clip.
pub fn clip_kind(name: &str) -> Option<bool> {
    if name.starts_with('.') {
        return None;
    }
    let ext = name.rsplit_once('.')?.1.to_ascii_lowercase();
    if ext == "insv" && name.to_ascii_uppercase().starts_with("LRV_") {
        return None; // Insta360 low-res proxy
    }
    if VIDEO.contains(&ext.as_str()) {
        Some(false)
    } else if PHOTO.contains(&ext.as_str()) {
        Some(true)
    } else {
        None
    }
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Clip {
    /// Path on the card relative to its root («PRIVATE/M4ROOT/CLIP/C0001.MP4»).
    pub rel: String,
    pub path: String,
    pub name: String,
    pub size: u64,
    pub mtime: i64,
    pub photo: bool,
}

#[derive(Serialize, Clone, Debug)]
pub struct Card {
    pub root: String,
    pub name: String,
    pub card_id: String,
    /// «Sony», «DJI», «Insta360», «GoPro», «Canon», «Blackmagic», «Panasonic» or «» (just a card / flash drive).
    pub camera: String,
    /// Has a camera folder structure (DCIM, PRIVATE/M4ROOT, AVCHD, XDROOT, CONTENTS, .braw at the root).
    pub is_card: bool,
    /// A clip within the first three folder levels (a flash drive without camera structure still counts).
    pub shallow_media: bool,
    pub clips: Vec<Clip>,
    pub videos: u64,
    pub photos: u64,
    pub video_bytes: u64,
    pub photo_bytes: u64,
    pub first: i64,
    pub last: i64,
}

fn exists_ci(root: &Path, rel: &str) -> bool {
    // FAT/exFAT are case-insensitive anyway; on APFS test folders the camera's upper case is what we make.
    root.join(rel).exists() || root.join(rel.to_ascii_lowercase()).exists()
}

fn markers(root: &Path) -> bool {
    ["DCIM", "PRIVATE/M4ROOT", "PRIVATE/AVCHD", "AVCHD", "PRIVATE/PANA_GRP", "XDROOT", "CONTENTS"]
        .iter()
        .any(|m| exists_ci(root, m))
        || fs::read_dir(root).map(|d| d.flatten().any(|e| e.file_name().to_string_lossy().to_ascii_lowercase().ends_with(".braw"))).unwrap_or(false)
}

fn guess_camera(root: &Path, clips: &[Clip]) -> String {
    let has = |f: &dyn Fn(&Clip) -> bool| clips.iter().any(f);
    let up = |c: &Clip| c.name.to_ascii_uppercase();
    if exists_ci(root, "PRIVATE/M4ROOT") || has(&|c| up(c).starts_with("DSC") && up(c).ends_with(".ARW")) {
        "Sony"
    } else if has(&|c| up(c).starts_with("DJI_")) {
        "DJI"
    } else if has(&|c| { let u = up(c); u.ends_with(".INSV") || u.ends_with(".INSP") }) {
        "Insta360"
    } else if has(&|c| { let u = up(c); u.starts_with("GX") || u.starts_with("GH") || u.starts_with("GOPR") || u.ends_with(".GPR") }) {
        "GoPro"
    } else if has(&|c| { let u = up(c); u.starts_with("MVI_") || u.ends_with(".CR3") || u.ends_with(".CR2") || u.ends_with(".CRM") }) {
        "Canon"
    } else if has(&|c| up(c).ends_with(".BRAW")) {
        "Blackmagic"
    } else if exists_ci(root, "PRIVATE/PANA_GRP") || has(&|c| up(c).ends_with(".RW2")) {
        "Panasonic"
    } else {
        ""
    }
    .to_string()
}

fn mtime_of(m: &fs::Metadata) -> i64 {
    m.mtime()
}

fn walk(root: &Path, dir: &Path, card: bool, out: &mut Vec<Clip>) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    let mut entries: Vec<_> = rd.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let name = e.file_name().to_string_lossy().nfc().collect::<String>();
        if name.starts_with('.') || out.len() >= 50_000 {
            continue;
        }
        let Ok(m) = fs::symlink_metadata(e.path()) else { continue };
        if m.is_dir() {
            if card && SERVICE_DIRS.contains(&name.to_ascii_lowercase().as_str()) {
                continue;
            }
            walk(root, &e.path(), card, out);
        } else if m.is_file()
            && m.len() > 0
            && let Some(photo) = clip_kind(&name)
        {
            let rel = e.path().strip_prefix(root).unwrap_or(&e.path()).to_string_lossy().nfc().collect::<String>();
            out.push(Clip { rel, path: e.path().to_string_lossy().into_owned(), name, size: m.len(), mtime: mtime_of(&m), photo });
        }
    }
}

/// The volume UUID of a mounted card (`diskutil`), or a stand-in for a plain folder (tests).
pub fn card_id(root: &Path) -> String {
    let is_mount = match (fs::metadata(root), root.parent().map(fs::metadata)) {
        (Ok(a), Some(Ok(b))) => a.dev() != b.dev(),
        _ => false,
    };
    if is_mount {
        if let Ok(o) = std::process::Command::new("/usr/sbin/diskutil").args(["info", "-plist"]).arg(root).output() {
            let s = String::from_utf8_lossy(&o.stdout);
            if let Some(i) = s.find("<key>VolumeUUID</key>")
                && let Some(v) = s[i..].split("<string>").nth(1).and_then(|r| r.split("</string>").next())
            {
                return v.to_string();
            }
        }
        return format!("name:{}", root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
    }
    format!("path:{}", root.display())
}

pub fn scan(root: &Path, id: &str) -> Result<Card, String> {
    if !root.is_dir() {
        return Err(format!("нема диска {}", root.display()));
    }
    let is_card = markers(root);
    let mut clips = Vec::new();
    walk(root, root, is_card, &mut clips);
    let (mut videos, mut photos, mut vb, mut pb) = (0, 0, 0, 0);
    for c in &clips {
        if c.photo { photos += 1; pb += c.size } else { videos += 1; vb += c.size }
    }
    Ok(Card {
        root: root.to_string_lossy().into_owned(),
        name: root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
        card_id: if id.is_empty() { card_id(root) } else { id.to_string() },
        camera: guess_camera(root, &clips),
        is_card,
        shallow_media: clips.iter().any(|c| c.rel.matches('/').count() <= 3),
        first: clips.iter().map(|c| c.mtime).min().unwrap_or(0),
        last: clips.iter().map(|c| c.mtime).max().unwrap_or(0),
        videos,
        photos,
        video_bytes: vb,
        photo_bytes: pb,
        clips,
    })
}

// ───────────────────────── history ─────────────────────────

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct Rec {
    pub size: u64,
    pub mtime: i64,
    pub hash: String,
    pub dest: String,
    pub at: i64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct CardHist {
    pub name: String,
    pub files: BTreeMap<String, Rec>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct History {
    #[serde(default)]
    pub cards: BTreeMap<String, CardHist>,
    #[serde(default)]
    pub muted: Vec<String>,
    /// Folders offloaded into, newest first (at most 5).
    #[serde(default)]
    pub recent: Vec<String>,
}

fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// The history file: the argument, else `RUSTLIFT_OFFLOAD_HISTORY` (tests), else the real one.
pub fn history_file(arg: &str) -> PathBuf {
    if !arg.is_empty() {
        return PathBuf::from(arg);
    }
    if let Ok(p) = std::env::var("RUSTLIFT_OFFLOAD_HISTORY")
        && !p.is_empty()
    {
        return PathBuf::from(p);
    }
    PathBuf::from(std::env::var("HOME").unwrap_or_default()).join("Library/Application Support/Rustlift/offload.json")
}

fn lock() -> &'static Mutex<()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(()))
}

pub fn load(file: &Path) -> History {
    fs::read(file).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn save(file: &Path, h: &History) -> Result<(), String> {
    if let Some(d) = file.parent() {
        fs::create_dir_all(d).map_err(|e| e.to_string())?;
    }
    let tmp = file.with_extension("json.tmp");
    fs::write(&tmp, serde_json::to_vec_pretty(h).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    fs::rename(&tmp, file).map_err(|e| e.to_string())
}

fn edit(file: &Path, f: impl FnOnce(&mut History)) -> Result<(), String> {
    let _g = lock().lock().unwrap();
    let mut h = load(file);
    f(&mut h);
    save(file, &h)
}

pub fn mute(file: &Path, id: &str, on: bool) -> Result<(), String> {
    edit(file, |h| {
        h.muted.retain(|m| m != id);
        if on {
            h.muted.push(id.to_string());
        }
    })
}

/// A history record still stands when its file is where it went, with the same size.
fn rec_holds(r: &Rec, c: &Clip) -> bool {
    r.size == c.size && r.mtime == c.mtime && fs::metadata(&r.dest).map(|m| m.len() == c.size).unwrap_or(false)
}

// ───────────────────────── plan ─────────────────────────

#[derive(Serialize, Clone, Debug)]
pub struct Item {
    pub rel: String,
    pub src: String,
    pub name: String,
    pub size: u64,
    pub photo: bool,
    /// «copy» new · «check» a file of that name and size is already in the folder (hashes decide) ·
    /// «before» offloaded earlier (history), file still there.
    pub action: String,
    /// Where it goes (copy/check) or where it is (before).
    pub dest: String,
}

#[derive(Serialize, Clone, Debug)]
pub struct Plan {
    pub card: Card,
    pub dest: String,
    pub items: Vec<Item>,
    pub to_copy: u64,
    pub to_check: u64,
    pub copy_bytes: u64,
    pub before: u64,
    /// Folders the «before» clips are in.
    pub before_dirs: Vec<String>,
    pub videos_here: u64,
    pub photos_here: u64,
    pub need: u64,
    pub free: u64,
    pub enough: bool,
    pub muted: bool,
    pub recent: Vec<String>,
}

fn free_override() -> &'static Mutex<Option<u64>> {
    static F: OnceLock<Mutex<Option<u64>>> = OnceLock::new();
    F.get_or_init(|| Mutex::new(None))
}
/// Tests: pretend the destination has this much free space.
pub fn set_free_override(v: Option<u64>) {
    *free_override().lock().unwrap() = v;
}

/// (free, total) of the disk holding `p` (or its nearest existing parent); right on exFAT too.
pub fn disk_space(p: &Path) -> (u64, u64) {
    let mut q = p.to_path_buf();
    while !q.exists() {
        if !q.pop() {
            return (0, 0);
        }
    }
    let c = std::ffi::CString::new(q.as_os_str().as_bytes()).unwrap_or_default();
    // SAFETY: statvfs fills the zeroed struct; c is a valid C string.
    let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut s) } != 0 {
        return (0, 0);
    }
    let free = s.f_bavail as u64 * s.f_frsize as u64;
    let total = s.f_blocks as u64 * s.f_frsize as u64;
    (free_override().lock().unwrap().unwrap_or(free), total)
}

fn target_dir(dest: &Path, photo: bool) -> PathBuf {
    if photo { dest.join(PHOTO_DIR) } else { dest.to_path_buf() }
}

/// «C0001.MP4», «C0001 2.MP4», «C0001 3.MP4»… — same naming as `ops::unique_path`.
fn candidate(dir: &Path, name: &str, n: u32) -> PathBuf {
    if n <= 1 {
        return dir.join(name);
    }
    match name.rfind('.') {
        Some(i) if i > 0 => dir.join(format!("{} {n}{}", &name[..i], &name[i..])),
        _ => dir.join(format!("{name} {n}")),
    }
}

/// What would happen; `dest` empty — only what the history knows (the banner: how many are new).
pub fn plan(root: &Path, dest: &Path, id: &str, hist_file: &Path) -> Result<Plan, String> {
    let card = scan(root, id)?;
    let hist = load(hist_file);
    let known = hist.cards.get(&card.card_id);
    let has_dest = !dest.as_os_str().is_empty();
    if has_dest && dest.starts_with(root) {
        return Err("тека на самій картці — обери теку на іншому диску".into());
    }
    let mut items = Vec::new();
    let mut taken: HashSet<PathBuf> = HashSet::new();
    let mut before_dirs: Vec<String> = Vec::new();
    for c in &card.clips {
        if let Some(r) = known.and_then(|k| k.files.get(&c.rel)).filter(|r| rec_holds(r, c)) {
            let d = Path::new(&r.dest).parent().map(|p| {
                if p.file_name().is_some_and(|n| n.to_string_lossy().nfc().collect::<String>() == PHOTO_DIR) { p.parent().unwrap_or(p) } else { p }
            });
            if let Some(d) = d.map(|d| d.to_string_lossy().into_owned())
                && !before_dirs.contains(&d)
            {
                before_dirs.push(d);
            }
            items.push(Item { rel: c.rel.clone(), src: c.path.clone(), name: c.name.clone(), size: c.size, photo: c.photo, action: "before".into(), dest: r.dest.clone() });
            continue;
        }
        let (action, target) = if has_dest {
            let dir = target_dir(dest, c.photo);
            let mut n = 1;
            loop {
                let p = candidate(&dir, &c.name, n);
                if taken.contains(&p) {
                    n += 1;
                    continue;
                }
                match fs::metadata(&p) {
                    Ok(m) if m.len() == c.size => break ("check", p),
                    Ok(_) => n += 1,
                    Err(_) => break ("copy", p),
                }
            }
        } else {
            ("copy", PathBuf::new())
        };
        if has_dest {
            taken.insert(target.clone());
        }
        items.push(Item { rel: c.rel.clone(), src: c.path.clone(), name: c.name.clone(), size: c.size, photo: c.photo, action: action.into(), dest: target.to_string_lossy().into_owned() });
    }
    let count = |a: &str| items.iter().filter(|i| i.action == a).count() as u64;
    let copy_bytes: u64 = items.iter().filter(|i| i.action == "copy").map(|i| i.size).sum();
    let (free, total) = if has_dest { disk_space(dest) } else { (0, 0) };
    let margin = (1u64 << 30).min(total / 20);
    let need = copy_bytes + if copy_bytes > 0 { margin } else { 0 };
    let here = |photo: bool| items.iter().filter(|i| i.photo == photo && i.action != "before").count() as u64;
    Ok(Plan {
        dest: dest.to_string_lossy().into_owned(),
        to_copy: count("copy"),
        to_check: count("check"),
        before: count("before"),
        before_dirs,
        videos_here: here(false),
        photos_here: here(true),
        copy_bytes,
        need,
        free,
        enough: !has_dest || free >= need,
        muted: hist.muted.contains(&card.card_id),
        recent: hist.recent.iter().filter(|r| Path::new(r).is_dir()).cloned().collect(),
        items,
        card,
    })
}

// ───────────────────────── run ─────────────────────────

#[derive(Serialize, Clone, Debug)]
pub struct Done {
    pub rel: String,
    pub name: String,
    pub dest: String,
    pub photo: bool,
    /// «copied» (verified now) · «exists» (was in the folder, hashes equal) · «before» (history) ·
    /// «failed» · «skipped» (stopped before it).
    pub status: String,
    pub error: Option<String>,
    pub hash: String,
}

#[derive(Serialize, Clone, Debug)]
pub struct Report {
    pub card_id: String,
    pub card: String,
    pub camera: String,
    pub root: String,
    pub dest: String,
    pub items: Vec<Done>,
    pub copied: u64,
    pub exists: u64,
    pub before: u64,
    pub failed: u64,
    pub skipped: u64,
    pub cancelled: bool,
    pub safe_to_format: bool,
    pub bytes: u64,
    pub secs: f64,
    pub error: Option<String>,
}

fn reports() -> &'static Mutex<HashMap<u64, Report>> {
    static R: OnceLock<Mutex<HashMap<u64, Report>>> = OnceLock::new();
    R.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The report of a finished offload job (None while it runs).
pub fn report(id: u64) -> Option<Report> {
    reports().lock().unwrap().get(&id).cloned()
}

fn corrupt_hook() -> &'static Mutex<Option<(String, u32)>> {
    static H: OnceLock<Mutex<Option<(String, u32)>>> = OnceLock::new();
    H.get_or_init(|| Mutex::new(None))
}
/// Tests: flip a byte of the written copy of `name` before it is verified, `times` times.
pub fn set_corrupt_hook(v: Option<(String, u32)>) {
    *corrupt_hook().lock().unwrap() = v;
}
fn maybe_corrupt(name: &str, part: &Path) {
    let mut g = corrupt_hook().lock().unwrap();
    if let Some((n, times)) = g.as_mut()
        && n == name
        && *times > 0
    {
        *times -= 1;
        if let Ok(mut b) = fs::read(part)
            && let Some(x) = b.first_mut()
        {
            *x ^= 0xff;
            let _ = fs::write(part, b);
        }
    }
}

/// Copies one clip into `part`, hashing what is read; then re-reads `part` from the disk and compares.
fn copy_verified(job: &Job, src: &Path, part: &Path, name: &str, size: u64, mtime: i64) -> Result<String, String> {
    let mut last = String::new();
    for _attempt in 0..2 {
        let base = job.done_bytes.load(std::sync::atomic::Ordering::Relaxed);
        let r = (|| -> io::Result<(u64, u64)> {
            let mut from = open_nocache(src)?;
            let mut to = File::create(part)?;
            let mut x = Xxh64::default();
            let mut buf = vec![0u8; CHUNK];
            let mut done = 0u64;
            loop {
                if job.is_cancelled() {
                    return Err(io::Error::new(io::ErrorKind::Interrupted, "скасовано"));
                }
                let n = from.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                x.update(&buf[..n]);
                to.write_all(&buf[..n])?;
                done += n as u64;
                job.done_bytes.fetch_add(n as u64, std::sync::atomic::Ordering::Relaxed);
                job.set_item(src, Some(done as f64 / size.max(1) as f64 * 0.5));
            }
            to.sync_all()?;
            drop(to);
            maybe_corrupt(name, part);
            let mut back = 0u64;
            let h2 = hash_file(part, Some(job), |n| {
                back += n;
                job.set_item(src, Some(0.5 + back as f64 / size.max(1) as f64 * 0.5));
            })?;
            Ok((x.digest(), h2))
        })();
        match r {
            Ok((a, b)) if a == b => {
                let t = UNIX_EPOCH + Duration::from_secs(mtime.max(0) as u64);
                File::options().write(true).open(part).and_then(|f| f.set_times(FileTimes::new().set_modified(t).set_accessed(t))).map_err(|e| e.to_string())?;
                return Ok(hex(a));
            }
            Ok((a, b)) => {
                last = format!("хеш не збігся (картка {}, копія {})", hex(a), hex(b));
                // Undo this attempt's progress before the retry.
                job.done_bytes.store(base, std::sync::atomic::Ordering::Relaxed);
            }
            Err(e) => return Err(if e.kind() == io::ErrorKind::Interrupted { "скасовано".into() } else { e.to_string() }),
        }
    }
    Err(last)
}

fn part_path(dir: &Path, name: &str) -> PathBuf {
    dir.join(format!(".rloffload-{name}.part"))
}

/// Runs the whole offload on the calling thread (tests, the example) and sets the job's final state.
pub fn run(job: &Job, root: &Path, dest: &Path, id: &str, hist_file: &Path) -> Report {
    let (rep, r) = run_inner(job, root, dest, id, hist_file);
    job.finish(r);
    rep
}

fn run_inner(job: &Job, root: &Path, dest: &Path, id: &str, hist_file: &Path) -> (Report, Result<(), String>) {
    let t0 = Instant::now();
    let mut rep = Report {
        card_id: String::new(), card: String::new(), camera: String::new(), root: root.to_string_lossy().into_owned(),
        dest: dest.to_string_lossy().into_owned(), items: vec![], copied: 0, exists: 0, before: 0, failed: 0, skipped: 0,
        cancelled: false, safe_to_format: false, bytes: 0, secs: 0.0, error: None,
    };
    let p = match plan(root, dest, id, hist_file) {
        Ok(p) => p,
        Err(e) => {
            rep.error = Some(e.clone());
            return (rep, Err(e));
        }
    };
    rep.card_id = p.card.card_id.clone();
    rep.card = p.card.name.clone();
    rep.camera = p.card.camera.clone();
    if dest.as_os_str().is_empty() {
        let e = "не обрано теку".to_string();
        rep.error = Some(e.clone());
        return (rep, Err(e));
    }
    if !p.enough {
        let e = format!("не вистачає місця: треба {} МБ, вільно {} МБ", p.need >> 20, p.free >> 20);
        rep.error = Some(e.clone());
        return (rep, Err(e));
    }
    let work: u64 = p.items.iter().map(|i| match i.action.as_str() { "copy" => i.size * 2, "check" => i.size * 2, _ => 0 }).sum();
    job.total_bytes.store(work, std::sync::atomic::Ordering::Relaxed);
    job.total_files.store(p.items.iter().filter(|i| i.action != "before").count() as u64, std::sync::atomic::Ordering::Relaxed);
    job.describe("розвантаження", [root, dest]);
    job.begin();
    // Tests only: hold the job while this gate file exists, so a check «is the card busy?» sees it running.
    if let Ok(g) = std::env::var("RUSTLIFT_OFFLOAD_GATE") {
        let t = Instant::now();
        while !g.is_empty() && Path::new(&g).exists() && t.elapsed() < Duration::from_secs(20) && !job.is_cancelled() {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    let _ = edit(hist_file, |h| {
        let d = dest.to_string_lossy().into_owned();
        h.recent.retain(|r| *r != d);
        h.recent.insert(0, d);
        h.recent.truncate(5);
        h.cards.entry(p.card.card_id.clone()).or_default().name = p.card.name.clone();
    });
    let clip_of: HashMap<&str, &Clip> = p.card.clips.iter().map(|c| (c.rel.as_str(), c)).collect();
    let mut made_dirs: HashSet<PathBuf> = HashSet::new();
    for it in &p.items {
        let c = clip_of[it.rel.as_str()];
        let mut d = Done { rel: it.rel.clone(), name: it.name.clone(), dest: it.dest.clone(), photo: it.photo, status: String::new(), error: None, hash: String::new() };
        if it.action == "before" {
            d.status = "before".into();
            rep.before += 1;
            rep.items.push(d);
            continue;
        }
        if job.is_cancelled() {
            d.status = "skipped".into();
            rep.skipped += 1;
            rep.items.push(d);
            continue;
        }
        let dir = target_dir(dest, it.photo);
        if !made_dirs.contains(&dir) {
            if let Err(e) = fs::create_dir_all(&dir) {
                d.status = "failed".into();
                d.error = Some(format!("не вдалося створити теку: {e}"));
                rep.failed += 1;
                rep.items.push(d);
                continue;
            }
            made_dirs.insert(dir.clone());
        }
        let result = place(job, c, &dir, it.size);
        job.set_item(Path::new(&c.path), None);
        job.done_files.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        match result {
            Ok((status, target, hash)) => {
                if status == "copied" {
                    rep.copied += 1;
                    rep.bytes += it.size;
                } else {
                    rep.exists += 1;
                }
                d.status = status.into();
                d.dest = target.to_string_lossy().into_owned();
                d.hash = hash.clone();
                let rec = Rec { size: c.size, mtime: c.mtime, hash, dest: d.dest.clone(), at: now() };
                let (cid, rel) = (p.card.card_id.clone(), c.rel.clone());
                let _ = edit(hist_file, |h| {
                    h.cards.entry(cid).or_default().files.insert(rel, rec);
                });
            }
            Err(e) if e == "скасовано" => {
                d.status = "skipped".into();
                rep.skipped += 1;
            }
            Err(e) => {
                d.status = "failed".into();
                d.error = Some(e);
                rep.failed += 1;
            }
        }
        rep.items.push(d);
    }
    rep.cancelled = job.is_cancelled();
    rep.safe_to_format = !rep.cancelled && rep.failed == 0 && rep.skipped == 0 && rep.items.len() == p.card.clips.len() && !p.card.clips.is_empty();
    rep.secs = t0.elapsed().as_secs_f64();
    let r = if rep.cancelled { Err("скасовано".into()) } else if rep.failed > 0 { Err(format!("не скопіювались: {}", rep.failed)) } else { Ok(()) };
    (rep, r)
}

/// Puts one clip into `dir`: an equal file already there (same name or «name 2»…, hashes equal) is kept,
/// otherwise a verified copy under the first free name. Never overwrites.
fn place(job: &Job, c: &Clip, dir: &Path, size: u64) -> Result<(&'static str, PathBuf, String), String> {
    let mut n = 1;
    let mut src_hash: Option<u64> = None;
    let target = loop {
        let cand = candidate(dir, &c.name, n);
        match fs::metadata(&cand) {
            Err(_) => break cand,
            Ok(m) if m.len() == size => {
                let sh = match src_hash {
                    Some(h) => h,
                    None => {
                        let h = hash_file(Path::new(&c.path), Some(job), |b| { job.done_bytes.fetch_add(b, std::sync::atomic::Ordering::Relaxed); }).map_err(err)?;
                        src_hash = Some(h);
                        h
                    }
                };
                let th = hash_file(&cand, Some(job), |b| { job.done_bytes.fetch_add(b, std::sync::atomic::Ordering::Relaxed); }).map_err(err)?;
                if th == sh {
                    return Ok(("exists", cand, hex(sh)));
                }
                n += 1;
            }
            Ok(_) => n += 1,
        }
    };
    let part = part_path(dir, &c.name);
    let r = copy_verified(job, Path::new(&c.path), &part, &c.name, size, c.mtime);
    match r {
        Ok(h) => {
            if fs::symlink_metadata(&target).is_ok() {
                let _ = fs::remove_file(&part); // part only: someone took the name meanwhile
                return Err(format!("назву {} щойно зайняли", target.display()));
            }
            fs::rename(&part, &target).map_err(|e| {
                let _ = fs::remove_file(&part); // part only
                e.to_string()
            })?;
            Ok(("copied", target, h))
        }
        Err(e) => {
            let _ = fs::remove_file(&part); // part only: a failed or stopped copy leaves nothing behind
            Err(e)
        }
    }
}

fn err(e: io::Error) -> String {
    if e.kind() == io::ErrorKind::Interrupted { "скасовано".into() } else { e.to_string() }
}

/// Starts an offload as an ordinary core job (`rl_job_status` / `rl_job_cancel`); the report — `report(id)`.
pub fn start(root: PathBuf, dest: PathBuf, id: String, hist_file: PathBuf) -> Result<u64, String> {
    let p = plan(&root, &dest, &id, &hist_file)?;
    if !p.enough {
        return Err(format!("не вистачає місця: треба {}, вільно {}", human(p.need), human(p.free)));
    }
    let (jid, job): (u64, Arc<Job>) = ops::register_job();
    job.describe("розвантаження", [&root, &dest]);
    std::thread::spawn(move || {
        // The report is in place before the job says it is finished.
        let (rep, r) = run_inner(&job, &root, &dest, &id, &hist_file);
        reports().lock().unwrap().insert(jid, rep);
        job.finish(r);
    });
    Ok(jid)
}

fn human(b: u64) -> String {
    if b >= 1 << 30 { format!("{:.1} ГБ", b as f64 / (1u64 << 30) as f64) } else { format!("{} МБ", b >> 20) }
}

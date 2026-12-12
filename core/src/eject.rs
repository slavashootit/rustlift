//! «Безпечно вийняти» (T12): who still uses a disk (core jobs, programs with open files), what to warn about on
//! exFAT (names in NFD from the catalog), which other volumes share the physical disk, and the eject itself
//! (`sync`, then `diskutil eject` / `unmount`, forced only when asked).

use crate::{dupes, index, ops};
use regex::Regex;
use serde::Serialize;
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

// MARK: who holds files (lsof)

/// One open handle from `lsof -F pcftn`.
#[derive(Debug, Clone, PartialEq)]
pub struct Handle {
    pub fd: String,
    pub kind: String,
    pub name: String,
}

/// Raw lsof process record: pid, short command, handles.
#[derive(Debug, Clone, PartialEq)]
pub struct LsofProc {
    pub pid: i32,
    pub command: String,
    pub handles: Vec<Handle>,
}

/// Parses `lsof -F pcftn` output (one field per line: `p` pid, `c` command, `f` fd, `t` type, `n` name).
pub fn parse_lsof(out: &str) -> Vec<LsofProc> {
    let mut procs: Vec<LsofProc> = Vec::new();
    for line in out.lines() {
        let Some(tag) = line.chars().next() else { continue };
        let val = &line[tag.len_utf8()..];
        match tag {
            'p' => {
                if let Ok(pid) = val.parse() {
                    procs.push(LsofProc { pid, command: String::new(), handles: Vec::new() });
                }
            }
            'c' => {
                if let Some(p) = procs.last_mut() {
                    p.command = val.to_string();
                }
            }
            'f' => {
                if let Some(p) = procs.last_mut() {
                    p.handles.push(Handle { fd: val.to_string(), kind: String::new(), name: String::new() });
                }
            }
            't' => {
                if let Some(h) = procs.last_mut().and_then(|p| p.handles.last_mut()) {
                    h.kind = val.to_string();
                }
            }
            'n' => {
                if let Some(h) = procs.last_mut().and_then(|p| p.handles.last_mut()) {
                    h.name = unescape(val);
                }
            }
            _ => {}
        }
    }
    procs
}

/// lsof writes bytes it thinks unprintable as `\xD0`; Cyrillic names come out like that. Back to UTF-8.
pub fn unescape(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'\\' && i + 3 < b.len() && b[i + 1] == b'x'
            && let Some(v) = std::str::from_utf8(&b[i + 2..i + 4]).ok().and_then(|h| u8::from_str_radix(h, 16).ok())
        {
            out.push(v);
            i += 4;
            continue;
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// A program that keeps something open on the disk, said the way a person would.
#[derive(Serialize, Debug, Clone, PartialEq)]
pub struct Holder {
    pub pid: i32,
    /// «DaVinci Resolve», «Термінал (zsh)», «Spotlight».
    pub app: String,
    /// Open files (full paths, without repeats).
    pub files: Vec<String>,
    /// Open folders (not counting the working folder).
    pub dirs: usize,
    /// The program's working folder is on the disk (a shell `cd`-ed there).
    pub cwd: bool,
    /// macOS service that usually lets go by itself (Spotlight, file events, Quick Look).
    pub system: bool,
    /// Rustlift itself.
    pub own: bool,
    /// «DaVinci Resolve тримає 3 файли».
    pub text: String,
    /// What to do about it, or "".
    pub hint: String,
}

const SHELLS: &[&str] = &["zsh", "bash", "sh", "fish", "tcsh", "csh", "dash", "-zsh", "-bash"];

/// A person-friendly program name from the executable path (`ps -o comm=`) and lsof's short command.
/// Returns (name, is a macOS service).
pub fn app_name(exe: &str, short: &str) -> (String, bool) {
    // The outermost bundle wins: «…/Google Chrome.app/…/Google Chrome Helper.app/…» → Google Chrome.
    if let Some(i) = exe.find(".app/").or_else(|| exe.strip_suffix(".app").map(|s| s.len())) {
        let name = exe[..i].rsplit('/').next().unwrap_or(short);
        if !name.is_empty() {
            return (name.to_string(), false);
        }
    }
    let base = exe.rsplit('/').next().filter(|s| !s.is_empty()).unwrap_or(short);
    let base = if base.is_empty() { short } else { base };
    let lower = base.to_lowercase();
    if lower.starts_with("mds") || lower.starts_with("mdworker") || lower == "mdsync" || lower == "spotlight" {
        return ("Spotlight".into(), true);
    }
    if lower == "fseventsd" {
        return ("служба змін файлів macOS".into(), true);
    }
    if lower.contains("quicklook") || lower == "qlmanage" {
        return ("Quick Look".into(), true);
    }
    if lower == "revisiond" || lower == "backupd" || lower == "diskarbitrationd" || lower == "kernel_task" {
        return (format!("macOS ({base})"), true);
    }
    if SHELLS.contains(&lower.as_str()) {
        return (format!("Термінал ({})", lower.trim_start_matches('-')), false);
    }
    (base.to_string(), false)
}

/// «1 файл», «3 файли», «5 файлів».
pub fn files_word(n: usize) -> String {
    let (m10, m100) = (n % 10, n % 100);
    let w = if m10 == 1 && m100 != 11 {
        "файл"
    } else if (2..=4).contains(&m10) && !(12..=14).contains(&m100) {
        "файли"
    } else {
        "файлів"
    };
    format!("{n} {w}")
}

/// Groups lsof records into holders. `exe` maps pid → executable path (from `ps`); `own` is our pid.
pub fn holders_from(procs: &[LsofProc], exe: &BTreeMap<i32, String>, own: i32) -> Vec<Holder> {
    let mut out: Vec<Holder> = Vec::new();
    for p in procs {
        let path = exe.get(&p.pid).map(String::as_str).unwrap_or("");
        let (app, system) = app_name(path, &p.command);
        let mut files: Vec<String> = Vec::new();
        let (mut dirs, mut cwd) = (0usize, false);
        for h in &p.handles {
            if h.fd == "cwd" || h.fd == "rtd" {
                cwd |= h.fd == "cwd";
            } else if h.kind == "DIR" {
                dirs += 1;
            } else if !h.name.is_empty() && !files.contains(&h.name) {
                files.push(h.name.clone());
            }
        }
        if files.is_empty() && dirs == 0 && !cwd {
            continue;
        }
        let own = p.pid == own;
        let app = if own { "Rustlift".to_string() } else { app };
        let text = if !files.is_empty() {
            format!("{app} тримає {}", files_word(files.len()))
        } else if cwd {
            format!("{app} працює в теці на диску")
        } else {
            format!("{app} тримає відкриту теку")
        };
        let hint = if app.starts_with("Термінал") {
            "Закрий вкладку Термінала або перейди в ній з диска: cd ~".to_string()
        } else if system {
            "Служба macOS — зазвичай відпускає диск сама за кілька секунд".to_string()
        } else if !files.is_empty() {
            format!("Збережи й закрий у «{app}» файли з диска або закрий програму")
        } else {
            String::new()
        };
        out.push(Holder { pid: p.pid, app, files, dirs, cwd, system, own, text, hint });
    }
    // Programs first, then macOS services; bigger holders first.
    out.sort_by_key(|a| (a.system, a.own, std::cmp::Reverse(a.files.len())));
    out
}

fn run(cmd: &str, args: &[&str]) -> (bool, String, String) {
    match Command::new(cmd).args(args).output() {
        Ok(o) => (o.status.success(), String::from_utf8_lossy(&o.stdout).into_owned(), String::from_utf8_lossy(&o.stderr).into_owned()),
        Err(e) => (false, String::new(), e.to_string()),
    }
}

fn exe_paths(pids: &[i32]) -> BTreeMap<i32, String> {
    if pids.is_empty() {
        return BTreeMap::new();
    }
    let list = pids.iter().map(|p| p.to_string()).collect::<Vec<_>>().join(",");
    let (_, out, _) = run("/bin/ps", &["-o", "pid=,comm=", "-p", &list]);
    out.lines()
        .filter_map(|l| {
            let l = l.trim_start();
            let (pid, rest) = l.split_once(char::is_whitespace)?;
            Some((pid.parse().ok()?, rest.trim().to_string()))
        })
        .collect()
}

/// Programs holding anything on these mounted volumes (`lsof +f --`, no sudo: only this user's programs).
pub fn holders(mounts: &[PathBuf]) -> Vec<Holder> {
    let mut procs: Vec<LsofProc> = Vec::new();
    for m in mounts {
        let ms = m.to_string_lossy();
        let (_, out, _) = run("/usr/sbin/lsof", &["-n", "-P", "-w", "-F", "pcftn", "+f", "--", &ms]);
        for p in parse_lsof(&out) {
            match procs.iter_mut().find(|q| q.pid == p.pid) {
                Some(q) => q.handles.extend(p.handles),
                None => procs.push(p),
            }
        }
    }
    let exe = exe_paths(&procs.iter().map(|p| p.pid).collect::<Vec<_>>());
    holders_from(&procs, &exe, std::process::id() as i32)
}

/// «dissented by PID 123 (/usr/bin/tail)» lines of a failed `diskutil` call → (pid, executable).
pub fn parse_dissent(text: &str) -> Vec<(i32, String)> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| Regex::new(r"dissented by PID (\d+) \(([^)]*)\)").unwrap());
    let mut out: Vec<(i32, String)> = Vec::new();
    for c in re.captures_iter(text) {
        if let Ok(pid) = c[1].parse::<i32>()
            && !out.iter().any(|o| o.0 == pid)
        {
            out.push((pid, c[2].to_string()));
        }
    }
    out
}

// MARK: disks (diskutil)

/// `diskutil info -plist` as JSON.
pub fn disk_info(target: &str) -> Option<Value> {
    let o = Command::new("/usr/sbin/diskutil").args(["info", "-plist", target]).output().ok()?;
    if !o.status.success() {
        return None;
    }
    plist_json(&o.stdout)
}

fn plist_json(plist: &[u8]) -> Option<Value> {
    use std::io::Write;
    let mut ch = Command::new("/usr/bin/plutil")
        .args(["-convert", "json", "-o", "-", "-"])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .ok()?;
    ch.stdin.take()?.write_all(plist).ok()?;
    let o = ch.wait_with_output().ok()?;
    serde_json::from_slice(&o.stdout).ok()
}

/// The physical whole disk a volume lives on: for APFS the disk of its physical store (`disk6s1` → `disk6`),
/// otherwise `ParentWholeDisk`.
pub fn physical_whole(info: &Value) -> Option<String> {
    let store = info.get("APFSPhysicalStores").and_then(|s| s.get(0)).and_then(|s| s.get("APFSPhysicalStore")).and_then(Value::as_str);
    if let Some(s) = store {
        return Some(strip_partition(s));
    }
    info.get("ParentWholeDisk").and_then(Value::as_str).map(str::to_string)
}

/// `disk6s1` → `disk6`; `disk6` stays.
pub fn strip_partition(dev: &str) -> String {
    let d = dev.trim_start_matches("/dev/");
    match d.rfind('s') {
        Some(i) if i > 4 && d[i + 1..].chars().all(|c| c.is_ascii_digit()) && !d[i + 1..].is_empty() => d[..i].to_string(),
        _ => d.to_string(),
    }
}

/// Mounted local volumes as (device, mount point) from `mount` (`/dev/disk7s1 on /Volumes/X Y (apfs, …)`).
pub fn parse_mount(out: &str) -> Vec<(String, String)> {
    out.lines()
        .filter_map(|l| {
            let (dev, rest) = l.split_once(" on ")?;
            let mp = rest.rsplit_once(" (")?.0;
            dev.starts_with("/dev/disk").then(|| (dev.to_string(), mp.to_string()))
        })
        .collect()
}

#[derive(Serialize, Debug, Clone)]
pub struct Sibling {
    pub name: String,
    pub mount: String,
}

#[derive(Serialize, Debug, Clone)]
pub struct BusyJob {
    /// Core job id; 0 for the duplicate search.
    pub id: u64,
    /// «копіювання», «пошук дублікатів»…
    pub label: String,
    pub frac: f64,
}

/// Everything the window needs before ejecting one disk.
#[derive(Serialize, Debug, Clone)]
pub struct Check {
    pub name: String,
    pub mount: String,
    pub fs: String,
    pub exfat: bool,
    /// The disk is a disk image (hdiutil); tests eject only these.
    pub image: bool,
    pub internal: bool,
    /// Physical whole disk (`disk6`), "" when unknown.
    pub whole: String,
    /// Other mounted volumes on the same physical disk.
    pub siblings: Vec<Sibling>,
    /// Core jobs reading or writing the disk (or its siblings).
    pub jobs: Vec<BusyJob>,
    /// Programs with open files on the disk (or its siblings).
    pub holders: Vec<Holder>,
    /// Names stored as NFD, from the last catalog scan (exFAT only); None = unknown.
    pub nfd: Option<index::NfdInfo>,
    /// The catalog is being built right now (it is stopped by the eject itself).
    pub indexing: bool,
}

/// Jobs that use the disk at `mount` (or any of `extra` mounts) and the duplicate search over `uuids`.
pub fn busy(mounts: &[PathBuf], uuids: &[String]) -> Vec<BusyJob> {
    let mut out: Vec<BusyJob> = Vec::new();
    for m in mounts {
        for (id, label, frac) in ops::jobs_on(m) {
            if !out.iter().any(|j| j.id == id) {
                out.push(BusyJob { id, label: if label.is_empty() { "завдання".into() } else { label }, frac });
            }
        }
    }
    if let Some(frac) = uuids.iter().find_map(|u| dupes::busy_on(u)) {
        out.push(BusyJob { id: 0, label: "пошук дублікатів".into(), frac });
    }
    out
}

/// Builds the check for the volume mounted at `mount`; `uuid` is its catalog key (volume UUID or `name:X`).
/// `with_holders` = false skips lsof (fast first look).
pub fn check(mount: &Path, uuid: &str, with_holders: bool) -> Result<Check, String> {
    let ms = mount.to_string_lossy().into_owned();
    let info = disk_info(&ms).ok_or_else(|| format!("«{ms}» не змонтовано"))?;
    let s = |k: &str| info.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let fs = s("FilesystemType");
    let whole = physical_whole(&info).unwrap_or_default();
    let mut siblings = Vec::new();
    if !whole.is_empty() {
        let (_, mout, _) = run("/sbin/mount", &[]);
        for (dev, mp) in parse_mount(&mout) {
            if mp == ms || !mp.starts_with("/Volumes/") {
                continue;
            }
            // Cheap filter first: same disk number family or an APFS container (needs diskutil to tell).
            if let Some(i) = disk_info(&dev)
                && physical_whole(&i).as_deref() == Some(whole.as_str())
            {
                siblings.push(Sibling { name: mp.rsplit('/').next().unwrap_or(&mp).to_string(), mount: mp });
            }
        }
    }
    let mut mounts = vec![mount.to_path_buf()];
    mounts.extend(siblings.iter().map(|s| PathBuf::from(&s.mount)));
    let exfat = fs.eq_ignore_ascii_case("exfat") || fs.eq_ignore_ascii_case("msdos");
    let uuids = vec![uuid.to_string()];
    Ok(Check {
        name: { let n = s("VolumeName"); if n.is_empty() { ms.rsplit('/').next().unwrap_or("").to_string() } else { n } },
        mount: ms,
        fs: s("FilesystemUserVisibleName"),
        exfat,
        image: s("BusProtocol") == "Disk Image",
        internal: info.get("Internal").and_then(Value::as_bool).unwrap_or(false),
        whole,
        siblings,
        jobs: busy(&mounts, &uuids),
        holders: if with_holders { holders(&mounts) } else { Vec::new() },
        nfd: if exfat { index::nfd_info(uuid) } else { None },
        indexing: index::scanning(uuid),
    })
}

/// What the exFAT warning says, or "" when there is nothing to warn about (rules in one place, tested).
pub fn nfd_warning(c: &Check) -> String {
    if !c.exfat {
        return String::new();
    }
    match &c.nfd {
        Some(n) if n.count > 0 => format!(
            "На «{}» {} {} у формі macOS (NFD): на Windows літери «й», «ї» в {} можуть розсипатися.",
            c.name,
            n.count,
            names_word(n.count),
            if n.count == 1 { "ній" } else { "них" }
        ),
        _ => String::new(),
    }
}

fn names_word(n: u64) -> &'static str {
    let (m10, m100) = (n % 10, n % 100);
    if m10 == 1 && m100 != 11 {
        "назва"
    } else if (2..=4).contains(&m10) && !(12..=14).contains(&m100) {
        "назви"
    } else {
        "назв"
    }
}

// MARK: eject

#[derive(Serialize, Debug, Clone, Default)]
pub struct Outcome {
    pub ok: bool,
    /// Names of the volumes that went away.
    pub ejected: Vec<String>,
    /// diskutil's own words when it failed.
    pub error: String,
    /// Programs that refused (from diskutil's «dissented by PID …»), said the friendly way.
    pub dissenters: Vec<Holder>,
}

/// Flushes writes, stops a catalog scan of the disk, and ejects: the whole physical disk (all its volumes) when
/// `all`, otherwise only this volume (`unmount`). `force` only after the person confirmed it.
/// With `RUSTLIFT_EJECT_ONLY_IMAGES=1` (tests, validator) only disk images are ever touched.
pub fn eject(mount: &Path, uuid: &str, all: bool, force: bool) -> Result<Outcome, String> {
    let ms = mount.to_string_lossy().into_owned();
    let info = disk_info(&ms).ok_or_else(|| format!("«{ms}» уже не змонтовано"))?;
    let image = info.get("BusProtocol").and_then(Value::as_str) == Some("Disk Image");
    if std::env::var("RUSTLIFT_EJECT_ONLY_IMAGES").is_ok_and(|v| v == "1") && !image {
        return Err(format!("тестовий режим: «{ms}» не образ диска — не чіпаю"));
    }
    if ms == "/" || (info.get("Internal").and_then(Value::as_bool).unwrap_or(false) && !image) {
        return Err("Внутрішній диск Мака не виймається".into());
    }
    let name = info.get("VolumeName").and_then(Value::as_str).unwrap_or("").to_string();
    let whole = physical_whole(&info);
    let mut names = vec![name.clone()];
    if all && let Some(w) = &whole {
        let (_, mout, _) = run("/sbin/mount", &[]);
        for (dev, mp) in parse_mount(&mout) {
            if mp != ms && disk_info(&dev).and_then(|i| physical_whole(&i)).as_deref() == Some(w.as_str()) {
                names.push(mp.rsplit('/').next().unwrap_or(&mp).to_string());
            }
        }
    }
    index::stop_scan(uuid);
    run("/bin/sync", &[]);
    let du = "/usr/sbin/diskutil";
    let attempt = || match (all, &whole, force) {
        (true, Some(w), false) => run(du, &["eject", w]),
        (true, Some(w), true) => {
            let r = run(du, &["unmountDisk", "force", w]);
            if r.0 { run(du, &["eject", w]) } else { r }
        }
        (_, _, false) => run(du, &["unmount", &ms]),
        (_, _, true) => run(du, &["unmount", "force", &ms]),
    };
    // Spotlight and other macOS services often hold a freshly plugged disk for a moment and then let go by
    // themselves: when only they refused, try again (up to 4 times, a second apart) instead of bothering the person.
    let mut tries = 0;
    let text = loop {
        let (ok, out, err) = attempt();
        if ok {
            return Ok(Outcome { ok: true, ejected: names, ..Default::default() });
        }
        let text = format!("{out}\n{err}");
        let only_services = {
            let d = parse_dissent(&text);
            !d.is_empty() && d.iter().all(|(_, exe)| app_name(exe, exe).1)
        };
        tries += 1;
        if !only_services || tries >= 4 {
            break text;
        }
        std::thread::sleep(std::time::Duration::from_secs(1));
    };
    let raw = parse_dissent(&text);
    let exe: BTreeMap<i32, String> = raw.iter().cloned().collect();
    let procs: Vec<LsofProc> = raw
        .iter()
        .map(|(pid, _)| LsofProc { pid: *pid, command: String::new(), handles: vec![Handle { fd: "?".into(), kind: "DIR".into(), name: String::new() }] })
        .collect();
    let mut dissenters = holders_from(&procs, &exe, std::process::id() as i32);
    for d in &mut dissenters {
        d.text = format!("{} не відпускає диск", d.app);
    }
    let error = text.lines().map(str::trim).filter(|l| !l.is_empty()).collect::<Vec<_>>().join(" · ");
    Ok(Outcome { ok: false, ejected: Vec::new(), error, dissenters })
}

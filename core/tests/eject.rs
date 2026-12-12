//! T12 «Безпечно вийняти»: lsof parsing, friendly names, diskutil messages, exFAT/NFD rules, and live runs on
//! disk images this test makes itself (`hdiutil`). Real disks are never touched: `RUSTLIFT_EJECT_ONLY_IMAGES=1`
//! makes the core refuse anything that is not a disk image.

use rlcore::eject::{self, Check};
use rlcore::{index, ops};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

const LSOF: &str = "p501\ncResolve\nf34\ntREG\nn/Volumes/X/проєкт/кліп_1.mov\nf35\ntREG\nn/Volumes/X/проєкт/кліп_2.mov\nf36\ntREG\nn/Volumes/X/проєкт/кліп_2.mov\nf37\ntREG\nn/Volumes/X/база.db\np777\nczsh\nfcwd\ntDIR\nn/Volumes/X/проєкт\np88\ncmds_stores\nf5\ntREG\nn/Volumes/X/.Spotlight-V100/store.db\np900\ncFinder\nf12\ntDIR\nn/Volumes/X\n";

#[test]
fn lsof_holders_said_like_a_person() {
    let procs = eject::parse_lsof(LSOF);
    assert_eq!(procs.len(), 4);
    assert_eq!(procs[0].handles.len(), 4);
    assert_eq!(procs[1].handles[0].fd, "cwd");
    let mut exe = BTreeMap::new();
    exe.insert(501, "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/MacOS/Resolve".to_string());
    exe.insert(777, "-zsh".to_string());
    exe.insert(88, "/System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Support/mds_stores".to_string());
    exe.insert(900, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder".to_string());
    let h = eject::holders_from(&procs, &exe, 900);
    let texts: Vec<&str> = h.iter().map(|h| h.text.as_str()).collect();
    assert_eq!(texts, ["DaVinci Resolve тримає 3 файли", "Термінал (zsh) працює в теці на диску", "Rustlift тримає відкриту теку", "Spotlight тримає 1 файл"], "{h:#?}");
    assert!(h[0].hint.contains("DaVinci Resolve"));
    assert!(h[1].hint.contains("cd ~"));
    assert!(h[3].system && !h[0].system && h[2].own);
}

#[test]
fn lsof_escaped_cyrillic() {
    let p = eject::parse_lsof("p1\nctail\nf4\ntREG\nn/Volumes/X/\\xd0\\xb6\\xd1\\x83\\xd1\\x80.txt\n");
    assert_eq!(p[0].handles[0].name, "/Volumes/X/жур.txt");
    assert_eq!(eject::unescape("a\\x"), "a\\x");
}

#[test]
fn friendly_names_and_words() {
    assert_eq!(eject::app_name("/Applications/Google Chrome.app/Contents/Frameworks/X.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper", "Google"), ("Google Chrome".into(), false));
    assert_eq!(eject::app_name("/usr/bin/tail", "tail"), ("tail".into(), false));
    assert_eq!(eject::app_name("tail", "tail"), ("tail".into(), false));
    assert_eq!(eject::app_name("", "mdworker_shared"), ("Spotlight".into(), true));
    assert_eq!(eject::app_name("/System/Library/Frameworks/QuickLook.framework/QuickLookUIService", "QuickLookUISe"), ("Quick Look".into(), true));
    assert_eq!(eject::app_name("/bin/bash", "bash"), ("Термінал (bash)".into(), false));
    for (n, w) in [(1, "1 файл"), (3, "3 файли"), (5, "5 файлів"), (11, "11 файлів"), (21, "21 файл"), (22, "22 файли"), (14, "14 файлів")] {
        assert_eq!(eject::files_word(n), w);
    }
}

#[test]
fn diskutil_and_mount_parsing() {
    let t = "Unmount of disk5 failed: at least one volume could not be unmounted\nUnmount was dissented by PID 16503 (/usr/bin/tail)\nDissenter parent PPID 16502 (/bin/zsh)\nVolume X on disk5s1 failed to unmount: dissented by PID 16503 (/usr/bin/tail)\n";
    assert_eq!(eject::parse_dissent(t), vec![(16503, "/usr/bin/tail".to_string())]);
    assert_eq!(eject::strip_partition("disk6s1"), "disk6");
    assert_eq!(eject::strip_partition("/dev/disk12s3"), "disk12");
    assert_eq!(eject::strip_partition("disk7"), "disk7");
    let m = "/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)\nmap auto_home on /System/Volumes/Data/home (autofs)\n/dev/disk9s1 on /Volumes/Seagate Hub (exfat, local, nodev)\n";
    assert_eq!(eject::parse_mount(m), vec![("/dev/disk3s1s1".into(), "/".into()), ("/dev/disk9s1".into(), "/Volumes/Seagate Hub".into())]);
}

fn blank_check(exfat: bool, nfd: Option<index::NfdInfo>) -> Check {
    Check {
        name: "WORK_SSD".into(),
        mount: "/Volumes/WORK_SSD".into(),
        fs: if exfat { "ExFAT".into() } else { "APFS".into() },
        exfat,
        image: false,
        internal: false,
        whole: "disk9".into(),
        siblings: vec![],
        jobs: vec![],
        holders: vec![],
        nfd,
        indexing: false,
    }
}

#[test]
fn nfd_from_the_catalog_and_the_exfat_rule() {
    let dir = scratch().join(format!("nfd-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    let disk = dir.join("disk");
    fs::create_dir_all(disk.join("Проєкт")).unwrap();
    // «й» decomposed (и + U+0306) and «ї» decomposed (і + U+0308): how Finder writes them.
    fs::write(disk.join("Проєкт/Київ_мо\u{0438}\u{0306}.txt"), b"x").unwrap();
    fs::write(disk.join("Проєкт/\u{0456}\u{0308}жак.txt"), b"x").unwrap();
    fs::write(disk.join("Проєкт/звичайна.txt"), b"x").unwrap();
    // exFAT bookkeeping next to an NFD name is not the user's name: not counted.
    fs::write(disk.join("Проєкт/._Київ_мо\u{0438}\u{0306}.txt"), b"x").unwrap();
    index::init(&dir.join("index"));
    assert!(index::start_scan("NFDTEST".into(), "NFDTEST".into(), vec![disk.clone()]));
    let t = Instant::now();
    while index::scanning("NFDTEST") && t.elapsed() < Duration::from_secs(10) {
        sleep(Duration::from_millis(20));
    }
    let info = index::nfd_info("NFDTEST").expect("sidecar written by the scan");
    assert_eq!(info.count, 2, "{info:?}");
    assert!(info.samples.iter().any(|s| s.ends_with("Київ_мой.txt")), "{info:?}");
    // Rules: exFAT with NFD → warning; APFS → nothing; exFAT without NFD or unknown → nothing.
    let w = eject::nfd_warning(&blank_check(true, Some(info.clone())));
    assert!(w.contains("2 назви") && w.contains("NFD") && w.contains("WORK_SSD"), "{w}");
    assert_eq!(eject::nfd_warning(&blank_check(false, Some(info))), "");
    assert_eq!(eject::nfd_warning(&blank_check(true, Some(index::NfdInfo::default()))), "");
    assert_eq!(eject::nfd_warning(&blank_check(true, None)), "");
    let _ = fs::remove_dir_all(&dir);
}

// MARK: live runs on disk images

fn scratch() -> PathBuf {
    std::env::var("RUSTLIFT_TEST_DIR").map(PathBuf::from).unwrap_or_else(|_| std::env::temp_dir())
}

/// Images attached by this test; detached (forced) on drop, whatever happens.
struct Images {
    dir: PathBuf,
    devs: Vec<String>,
}

impl Images {
    fn new() -> Images {
        let dir = scratch().join(format!("rl-eject-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        Images { dir, devs: Vec::new() }
    }
    /// Creates and attaches an image; returns its mount point.
    fn make(&mut self, fs_name: &str, vol: &str, size: &str) -> PathBuf {
        let file = self.dir.join(vol);
        let st = Command::new("hdiutil")
            .args(["create", "-quiet", "-size", size, "-type", "SPARSE", "-fs", fs_name, "-volname", vol])
            .arg(&file)
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(st.success(), "hdiutil create {vol}");
        let out = Command::new("hdiutil").args(["attach", "-nobrowse"]).arg(file.with_extension("sparseimage")).stderr(Stdio::null()).output().unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        let dev = text.lines().next().and_then(|l| l.split_whitespace().next()).unwrap().to_string();
        self.devs.push(dev);
        let mp = PathBuf::from(format!("/Volumes/{vol}"));
        assert!(mp.exists(), "{text}");
        mp
    }
}

/// A test process that holds a file open; killed on drop even if an assertion fails first.
struct Holder(std::process::Child);

impl Drop for Holder {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Drop for Images {
    fn drop(&mut self) {
        for d in &self.devs {
            let _ = Command::new("hdiutil").args(["detach", "-force", "-quiet", d]).stderr(Stdio::null()).status();
        }
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn uuid_of(mp: &Path) -> String {
    eject::disk_info(&mp.to_string_lossy()).and_then(|i| i.get("VolumeUUID").and_then(|v| v.as_str()).map(str::to_string)).unwrap_or_default()
}

fn gone(mp: &Path) -> bool {
    let t = Instant::now();
    while mp.exists() && t.elapsed() < Duration::from_secs(5) {
        sleep(Duration::from_millis(50));
    }
    !mp.exists()
}

#[test]
fn live_on_disk_images() {
    // SAFETY of the run: the core refuses every disk that is not an image while this is set.
    unsafe { std::env::set_var("RUSTLIFT_EJECT_ONLY_IMAGES", "1") };
    let tag = std::process::id() % 10000;
    let mut img = Images::new();

    // The guard itself: the Mac's own disk is refused.
    assert!(eject::eject(Path::new("/"), "", true, false).is_err());

    // 1. A free APFS disk: nothing in the way, ejects, the mount point goes away.
    let a = img.make("APFS", &format!("RLA{tag}"), "200m");
    let c = eject::check(&a, &uuid_of(&a), true).unwrap();
    assert!(c.image && !c.exfat && c.jobs.is_empty() && c.siblings.is_empty(), "{c:?}");
    assert!(c.holders.iter().all(|h| h.system), "{:?}", c.holders);
    let o = eject::eject(&a, &uuid_of(&a), true, false).unwrap();
    assert!(o.ok, "{o:?}");
    assert!(gone(&a));

    // 2. exFAT with a file held open by a test process (`tail -f`): the check names the program, a normal eject
    //    is refused with the program named, a forced one (after the person agreed) works.
    let x = img.make("ExFAT", &format!("RLX{tag}"), "200m");
    let ux = uuid_of(&x);
    fs::write(x.join("журнал.txt"), b"x\n").unwrap();
    // Declared after `img`, so it is dropped (killed) before the images are detached.
    let tail = Holder(Command::new("/usr/bin/tail").arg("-f").arg(x.join("журнал.txt")).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap());
    let tail_pid = tail.0.id() as i32;
    // Wait until lsof really sees the file open (a fixed pause was a flake under load).
    let t = Instant::now();
    let c = loop {
        let c = eject::check(&x, &ux, true).unwrap();
        if c.holders.iter().any(|h| h.pid == tail_pid && !h.files.is_empty()) || t.elapsed() > Duration::from_secs(10) {
            break c;
        }
        sleep(Duration::from_millis(100));
    };
    assert!(c.exfat && c.image, "{c:?}");
    let h = c.holders.iter().find(|h| h.pid == tail_pid).unwrap_or_else(|| panic!("tail not found: {:?}", c.holders));
    assert_eq!(h.text, "tail тримає 1 файл");
    assert!(h.files[0].ends_with("журнал.txt"));
    let o = eject::eject(&x, &ux, true, false).unwrap();
    assert!(!o.ok && o.dissenters.iter().any(|d| d.pid == tail_pid && d.app == "tail"), "{o:?}");
    assert!(x.exists());
    let o = eject::eject(&x, &ux, true, true).unwrap();
    assert!(o.ok, "{o:?}");
    assert!(gone(&x));
    drop(tail);

    // 3. A copy onto the disk is running: the check lists it (offer to wait); stopped → free → ejects.
    //    The source is a FIFO: the copy stays open until the test lets it go, so nothing depends on timing.
    let y = img.make("ExFAT", &format!("RLY{tag}"), "200m");
    let src = img.dir.join("труба");
    assert!(Command::new("/usr/bin/mkfifo").arg(&src).status().unwrap().success());
    let id = ops::start_job(ops::Kind::Copy, vec![src.clone()], y.clone());
    let jobs = eject::busy(std::slice::from_ref(&y), &[]);
    assert!(jobs.iter().any(|j| j.id == id && j.label == "копіювання"), "{jobs:?}");
    let c = eject::check(&y, &uuid_of(&y), false).unwrap();
    assert!(c.jobs.iter().any(|j| j.id == id), "{:?}", c.jobs);
    ops::cancel_job(id);
    // Let the copy go: open the FIFO for writing without blocking (fails while nobody reads it yet) and close it.
    let t = Instant::now();
    while ops::get_job(id).is_some_and(|j| j.active()) && t.elapsed() < Duration::from_secs(30) {
        use std::os::unix::fs::OpenOptionsExt;
        drop(fs::OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK).open(&src));
        sleep(Duration::from_millis(50));
    }
    assert!(eject::check(&y, &uuid_of(&y), false).unwrap().jobs.is_empty());
    // A job on another disk is not this disk's business.
    let (other, job) = ops::register_job();
    job.describe("перетворення", [Path::new("/tmp/elsewhere.mov")]);
    assert!(eject::check(&y, &uuid_of(&y), false).unwrap().jobs.iter().all(|j| j.id != other));
    job.finish(Ok(()));
    assert!(eject::eject(&y, &uuid_of(&y), true, false).unwrap().ok);
    assert!(gone(&y));

    // 4. One physical disk with two volumes: the check lists the other one; «all» ejects both,
    //    «only this one» leaves the other mounted.
    let p = img.make("APFS", &format!("RLP{tag}"), "600m");
    let container = eject::disk_info(&p.to_string_lossy()).and_then(|i| i.get("APFSContainerReference").and_then(|v| v.as_str()).map(str::to_string)).unwrap();
    let q_name = format!("RLQ{tag}");
    assert!(Command::new("diskutil").args(["apfs", "addVolume", &container, "APFS", &q_name]).stdout(Stdio::null()).status().unwrap().success());
    let q = PathBuf::from(format!("/Volumes/{q_name}"));
    assert!(q.exists());
    let c = eject::check(&p, &uuid_of(&p), false).unwrap();
    assert_eq!(c.siblings.iter().map(|s| s.name.as_str()).collect::<Vec<_>>(), [q_name.as_str()], "{c:?}");
    let o = eject::eject(&q, &uuid_of(&q), false, false).unwrap();
    assert!(o.ok && o.ejected == [q_name.clone()], "{o:?}");
    assert!(gone(&q) && p.exists());
    assert!(Command::new("diskutil").args(["mount", &q_name]).stdout(Stdio::null()).status().unwrap().success());
    assert!(q.exists());
    let o = eject::eject(&p, &uuid_of(&p), true, false).unwrap();
    assert!(o.ok && o.ejected.len() == 2, "{o:?}");
    assert!(gone(&p) && gone(&q));

    drop(img);
    // Nothing of ours stays attached.
    let mounted = String::from_utf8_lossy(&Command::new("/sbin/mount").output().unwrap().stdout).into_owned();
    assert!(!mounted.contains(&format!("{tag} (")), "{mounted}");
}

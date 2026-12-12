//! T9: jobs that wait for a disk. Throwaway folders play the disks; "unplugging" moves a disk folder
//! into a drawer folder and marks it offline, "plugging in" moves it back (possibly under another name).

use rlcore::index::{self, Catalog};
use rlcore::ops::Kind;
use rlcore::pending::{Poll, Queue};
use rlcore::volumes::Volume;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64};
use std::thread::sleep;
use std::time::{Duration, Instant};

struct Lab {
    base: PathBuf,
    mac: PathBuf,
    vols: Vec<Volume>,
}

impl Lab {
    fn new(name: &str) -> Lab {
        let base = std::env::temp_dir().join(format!("rl-pending-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let mac = base.join("mac");
        fs::create_dir_all(&mac).unwrap();
        fs::create_dir_all(base.join("Volumes")).unwrap();
        fs::create_dir_all(base.join("drawer")).unwrap();
        let root = Volume { uuid: "MAC".into(), name: "Macintosh HD".into(), path: mac.to_string_lossy().into(), total: 0, free: 0, fs: "APFS".into(), removable: false, online: true, last_seen: 0, image: false };
        Lab { base, mac, vols: vec![root] }
    }
    /// A removable disk, plugged in at Volumes/<name>.
    fn disk(&mut self, uuid: &str, name: &str) -> PathBuf {
        let p = self.base.join("Volumes").join(name);
        fs::create_dir_all(&p).unwrap();
        self.vols.push(Volume { uuid: uuid.into(), name: name.into(), path: p.to_string_lossy().into(), total: 0, free: 0, fs: "ExFAT".into(), removable: true, online: true, last_seen: 0, image: false });
        p
    }
    fn unplug(&mut self, uuid: &str) {
        let v = self.vols.iter_mut().find(|v| v.uuid == uuid).unwrap();
        fs::rename(&v.path, self.base.join("drawer").join(uuid)).unwrap();
        v.online = false;
    }
    /// Plugs back in under `mount_name` (macOS says "KINGSTON 1" when the old place is taken).
    fn plug(&mut self, uuid: &str, mount_name: &str) -> PathBuf {
        let p = self.base.join("Volumes").join(mount_name);
        fs::rename(self.drawer(uuid), &p).unwrap();
        let v = self.vols.iter_mut().find(|v| v.uuid == uuid).unwrap();
        v.path = p.to_string_lossy().into();
        v.online = true;
        p
    }
    fn drawer(&self, uuid: &str) -> PathBuf {
        self.base.join("drawer").join(uuid)
    }
    fn queue_file(&self) -> PathBuf {
        self.base.join("pending.json")
    }
}

impl Drop for Lab {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.base);
    }
}

fn write(p: &Path, bytes: usize) {
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    fs::write(p, vec![7u8; bytes]).unwrap();
}

/// Polls until nothing runs; returns every notice seen.
fn settle(q: &mut Queue, vols: &[Volume]) -> (Poll, Vec<rlcore::pending::Notice>) {
    let t0 = Instant::now();
    let mut notices = Vec::new();
    loop {
        let p = q.poll(vols);
        notices.extend(p.notices.iter().cloned());
        if !p.tasks.iter().any(|t| t.state == "running") && p.started.is_empty() || t0.elapsed() > Duration::from_secs(20) {
            return (p, notices);
        }
        sleep(Duration::from_millis(20));
    }
}

#[test]
fn copy_to_unplugged_disk_waits_survives_restart_and_runs_on_another_mount_point() {
    let mut lab = Lab::new("copy");
    let k = lab.disk("UUID-K", "KINGSTON");
    fs::create_dir_all(k.join("Архів")).unwrap();
    lab.unplug("UUID-K");
    let src = lab.mac.join("Рендери");
    write(&src.join("фінал.mov"), 3_000_000);
    write(&src.join("звук/voice.wav"), 1000);
    let one = lab.mac.join("кошторис.pdf");
    write(&one, 500);

    let mut q = Queue::open(&lab.queue_file());
    let added = q.add(Kind::Copy, &[src.clone(), one.clone()], &k.join("Архів"), &lab.vols).unwrap();
    assert!(added.now.is_empty(), "nothing can go now: {:?}", added.now);
    let t = added.task.expect("queued");
    assert_eq!(t.missing, vec!["KINGSTON"]);
    assert_eq!(t.files, 3);
    assert_eq!(t.bytes, 3_001_500);
    // Still unplugged: nothing happens.
    let p = q.poll(&lab.vols);
    assert!(p.started.is_empty());
    assert_eq!(p.tasks[0].state, "waiting");
    drop(q);

    // Restart: the queue comes back from the file.
    let mut q = Queue::open(&lab.queue_file());
    assert_eq!(q.tasks.len(), 1);
    let k1 = lab.plug("UUID-K", "KINGSTON 1");
    let (p, notices) = settle(&mut q, &lab.vols);
    assert!(p.tasks.is_empty(), "done jobs leave the queue: {:?}", p.tasks);
    assert_eq!(fs::metadata(k1.join("Архів/Рендери/фінал.mov")).unwrap().len(), 3_000_000);
    assert!(k1.join("Архів/Рендери/звук/voice.wav").exists());
    assert!(k1.join("Архів/кошторис.pdf").exists());
    assert!(src.exists(), "a copy keeps the original");
    assert_eq!(notices.len(), 1);
    assert_eq!(notices[0].volume, "KINGSTON");
    assert_eq!(notices[0].files, 3);
    assert!(notices[0].copied && !notices[0].moved && notices[0].problems == 0);
    // Saved queue is empty too.
    assert!(Queue::open(&lab.queue_file()).tasks.is_empty());
}

#[test]
fn move_from_unplugged_disk_deletes_original_only_after_verification() {
    let mut lab = Lab::new("move");
    let k = lab.disk("UUID-K", "KINGSTON");
    let clip = k.join("PROJECTS/Демо/clip.mov");
    write(&clip, 2_000_000);
    // The catalog was made while the disk was plugged in.
    index::init(&lab.base.join("no-index"));
    let nodes = index::build(std::slice::from_ref(&k), &[], &AtomicU64::new(0), &AtomicBool::new(false));
    index::insert(Catalog::new("UUID-K", "KINGSTON", 1, nodes));
    lab.unplug("UUID-K");
    let dest = lab.mac.join("Монтаж");
    fs::create_dir_all(&dest).unwrap();

    let mut q = Queue::open(&lab.queue_file());
    let t = q.add(Kind::Move, std::slice::from_ref(&clip), &dest, &lab.vols).unwrap().task.unwrap();
    assert_eq!(t.srcs[0].size, Some(2_000_000), "size comes from the catalog");
    assert!(t.srcs[0].mtime.is_some());
    let k = lab.plug("UUID-K", "KINGSTON");
    let (_, notices) = settle(&mut q, &lab.vols);
    assert_eq!(fs::metadata(dest.join("clip.mov")).unwrap().len(), 2_000_000);
    assert!(!k.join("PROJECTS/Демо/clip.mov").exists(), "moved: original gone after the check");
    assert!(notices[0].moved);
}

#[test]
fn changed_or_missing_source_needs_attention_and_nothing_is_overwritten() {
    let mut lab = Lab::new("changed");
    let k = lab.disk("UUID-K", "KINGSTON");
    write(&k.join("old.txt"), 10);
    lab.unplug("UUID-K");
    let a = lab.mac.join("a.txt");
    let b = lab.mac.join("b.txt");
    write(&a, 100);
    write(&b, 100);
    let mut q = Queue::open(&lab.queue_file());
    let ta = q.add(Kind::Move, std::slice::from_ref(&a), &k, &lab.vols).unwrap().task.unwrap();
    let tb = q.add(Kind::Copy, std::slice::from_ref(&b), &k, &lab.vols).unwrap().task.unwrap();
    write(&a, 250); // edited while waiting
    fs::remove_file(&b).unwrap(); // gone
    let k = lab.plug("UUID-K", "KINGSTON");
    let (p, notices) = settle(&mut q, &lab.vols);
    let sa = p.tasks.iter().find(|t| t.id == ta.id).unwrap();
    let sb = p.tasks.iter().find(|t| t.id == tb.id).unwrap();
    assert_eq!(sa.state, "attention");
    assert!(sa.note.contains("змінилося"), "{}", sa.note);
    assert_eq!(sb.state, "attention");
    assert!(sb.note.contains("зникло"), "{}", sb.note);
    assert!(!k.join("a.txt").exists() && !k.join("b.txt").exists());
    assert_eq!(fs::metadata(&a).unwrap().len(), 250, "the edited original stays");
    assert_eq!(notices.len(), 1);
    assert_eq!(notices[0].problems, 2);

    // Retry accepts the source as it is now; a taken name is never overwritten.
    write(&k.join("a.txt"), 1);
    q.retry(ta.id, &lab.vols).unwrap();
    let (p, _) = settle(&mut q, &lab.vols);
    assert!(!p.tasks.iter().any(|t| t.id == ta.id));
    assert_eq!(fs::metadata(k.join("a.txt")).unwrap().len(), 1, "existing file untouched");
    assert_eq!(fs::metadata(k.join("a 2.txt")).unwrap().len(), 250);
    assert!(!a.exists());
    // Cancel leaves files alone.
    assert!(q.cancel(tb.id).unwrap());
    assert!(q.tasks.is_empty());
}

#[test]
fn another_disk_with_the_same_name_does_not_start_the_job() {
    let mut lab = Lab::new("samename");
    let k = lab.disk("UUID-K", "KINGSTON");
    lab.unplug("UUID-K");
    let f = lab.mac.join("f.txt");
    write(&f, 5);
    let mut q = Queue::open(&lab.queue_file());
    q.add(Kind::Copy, &[f], &k, &lab.vols).unwrap();
    // A different stick, also called KINGSTON, at the same place.
    let other = lab.base.join("Volumes/KINGSTON");
    fs::create_dir_all(&other).unwrap();
    lab.vols.push(Volume { uuid: "UUID-OTHER".into(), name: "KINGSTON".into(), path: other.to_string_lossy().into(), total: 0, free: 0, fs: "".into(), removable: true, online: true, last_seen: 0, image: false });
    let p = q.poll(&lab.vols);
    assert!(p.started.is_empty());
    assert_eq!(p.tasks[0].state, "waiting");
    assert!(!other.join("f.txt").exists());
}

#[test]
fn mixed_sources_split_and_plugged_transfers_run_now() {
    let mut lab = Lab::new("mixed");
    let k = lab.disk("UUID-K", "KINGSTON");
    let s = lab.disk("UUID-S", "Seagate");
    write(&k.join("k.mov"), 10);
    write(&s.join("s.mov"), 10);
    let mut q = Queue::open(&lab.queue_file());
    // Everything plugged in: nothing queued.
    let a = q.add(Kind::Copy, &[k.join("k.mov")], &lab.mac, &lab.vols).unwrap();
    assert!(a.task.is_none() && a.now.len() == 1);
    lab.unplug("UUID-K");
    let a = q.add(Kind::Copy, &[k.join("k.mov"), s.join("s.mov")], &lab.mac, &lab.vols).unwrap();
    assert_eq!(a.now, vec![s.join("s.mov").to_string_lossy().into_owned()]);
    let t = a.task.unwrap();
    assert_eq!(t.srcs.len(), 1);
    assert_eq!(t.missing, vec!["KINGSTON"]);
    // Destination on the plugged Seagate, source on the unplugged KINGSTON: waits for KINGSTON only.
    let t2 = q.add(Kind::Copy, &[k.join("k.mov")], &s, &lab.vols).unwrap().task.unwrap();
    assert_eq!(t2.needs.len(), 2);
    assert_eq!(t2.missing, vec!["KINGSTON"]);
    // New destination: the Mac.
    let t2 = q.retarget(t2.id, &lab.mac.join("нова"), &lab.vols).unwrap();
    assert_eq!(t2.needs.len(), 1);
    lab.plug("UUID-K", "KINGSTON");
    let (p, n) = settle(&mut q, &lab.vols);
    assert!(p.tasks.is_empty(), "{:?}", p.tasks);
    assert!(lab.mac.join("k.mov").exists());
    assert!(lab.mac.join("нова/k.mov").exists(), "the destination folder is made");
    assert_eq!(n.len(), 1, "one notice for one disk");
    assert_eq!(n[0].files, 2);
}

#[test]
fn job_interrupted_by_quit_needs_attention() {
    let lab = Lab::new("quit");
    let file = lab.queue_file();
    fs::write(&file, r#"{"next":5,"tasks":[{"id":4,"kind":"copy","srcs":[],"dest":{"vol":"","volume":"","mount":"","rel":"/tmp"},"state":"running","created":1,"job":9,"files":1,"bytes":1,"needs":[]}]}"#).unwrap();
    let q = Queue::open(&file);
    assert_eq!(q.tasks[0].state, "attention");
    assert!(q.tasks[0].note.contains("перервано"));
    let again = Queue::open(&file);
    assert_eq!(again.tasks[0].state, "attention", "saved");
}

#[test]
fn move_keeps_original_when_the_copy_does_not_match() {
    // A failed move leaves the original; a good one removes it only after the whole-tree check.
    let lab = Lab::new("verify");
    let d = lab.mac.join("тека");
    write(&d.join("x.bin"), 1000);
    let job = rlcore::ops::Job::default();
    let r = rlcore::ops::run_job(&job, Kind::Move, std::slice::from_ref(&d), &d.join("всередину"));
    assert!(r.is_err());
    assert!(d.join("x.bin").exists());
    let out = lab.mac.join("out");
    fs::create_dir_all(&out).unwrap();
    rlcore::ops::run_job(&rlcore::ops::Job::default(), Kind::Move, std::slice::from_ref(&d), &out).unwrap();
    assert!(!d.exists() && out.join("тека/x.bin").exists());
}

#[test]
fn bookkeeping_files_do_not_count_as_changes() {
    // exFAT disks grow `._name` files for extended attributes; Finder drops `.DS_Store`.
    let mut lab = Lab::new("appledouble");
    let k = lab.disk("UUID-K", "KINGSTON");
    lab.unplug("UUID-K");
    let d = lab.mac.join("Тека");
    write(&d.join("a.mov"), 100);
    let mut q = Queue::open(&lab.queue_file());
    q.add(Kind::Move, std::slice::from_ref(&d), &k, &lab.vols).unwrap();
    write(&d.join(".DS_Store"), 6000);
    write(&d.join("._a.mov"), 4096);
    lab.plug("UUID-K", "KINGSTON");
    let (p, n) = settle(&mut q, &lab.vols);
    assert!(p.tasks.is_empty(), "{:?}", p.tasks);
    assert_eq!(n[0].problems, 0);
    assert!(!d.exists());
    assert_eq!(rlcore::ops::measure_content(&lab.base.join("Volumes/KINGSTON/Тека")).unwrap(), (100, 1));
}

#[test]
fn source_missing_from_an_old_catalog_still_moves() {
    // The catalog was made before the folder appeared: only "it exists" can be checked.
    let mut lab = Lab::new("oldcat");
    let k = lab.disk("UUID-OLD", "OLDCAT");
    let d = k.join("Нове/Рендери");
    write(&d.join("x.mov"), 50);
    lab.unplug("UUID-OLD");
    let mut q = Queue::open(&lab.queue_file());
    let t = q.add(Kind::Move, std::slice::from_ref(&d), &lab.mac, &lab.vols).unwrap().task.unwrap();
    assert!(t.srcs[0].unknown);
    let k = lab.plug("UUID-OLD", "OLDCAT");
    let (p, n) = settle(&mut q, &lab.vols);
    assert!(p.tasks.is_empty(), "{:?}", p.tasks);
    assert_eq!(n[0].problems, 0);
    assert!(lab.mac.join("Рендери/x.mov").exists() && !k.join("Нове/Рендери").exists());
}

#[test]
fn appledouble_companions_are_not_copied_as_files() {
    let lab = Lab::new("dotunderscore");
    let d = lab.mac.join("З флешки");
    write(&d.join("a.mov"), 10);
    write(&d.join("._a.mov"), 4096);
    write(&d.join("._сирота"), 5); // no companion: a real file, kept
    let out = lab.mac.join("out");
    fs::create_dir_all(&out).unwrap();
    rlcore::ops::run_job(&rlcore::ops::Job::default(), Kind::Copy, std::slice::from_ref(&d), &out).unwrap();
    assert!(out.join("З флешки/a.mov").exists());
    assert!(!out.join("З флешки/._a.mov").exists());
    assert!(out.join("З флешки/._сирота").exists());
}

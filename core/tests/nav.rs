//! T13: folder history and ⌘P, «what changed», the gathering shelf. Throwaway folders only.

use rlcore::assistant::{Ymd, local_today};
use rlcore::index::{self, Catalog};
use rlcore::nav::{self, History, Visit};
use rlcore::ops::Kind;
use rlcore::pending::Queue;
use rlcore::shelf::{Add, Shelf};
use rlcore::volumes::Volume;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use unicode_normalization::UnicodeNormalization;

struct Lab(PathBuf);
impl Lab {
    fn new(name: &str) -> Lab {
        let p = std::env::temp_dir().join(format!("rl-nav-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        Lab(p)
    }
    fn dir(&self, rel: &str) -> String {
        let p = self.0.join(rel);
        fs::create_dir_all(&p).unwrap();
        p.to_string_lossy().into_owned()
    }
    fn file(&self, rel: &str, mtime: i64) -> String {
        let p = self.0.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        let f = File::create(&p).unwrap();
        f.set_len(10).unwrap();
        f.set_modified(UNIX_EPOCH + Duration::from_secs(mtime as u64)).unwrap();
        p.to_string_lossy().into_owned()
    }
}
impl Drop for Lab {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64
}

fn vol(uuid: &str, name: &str, path: &str, removable: bool, online: bool) -> Volume {
    Volume { uuid: uuid.into(), name: name.into(), path: path.into(), total: 0, free: 0, fs: "APFS".into(), removable, online, last_seen: 0, image: false }
}

fn init_index() {
    let d = std::env::temp_dir().join(format!("rl-nav-index-{}", std::process::id()));
    fs::create_dir_all(&d).unwrap();
    index::init(&d);
}

fn catalog(uuid: &str, name: &str, root: &str) -> Catalog {
    let nodes = index::build(&[PathBuf::from(root)], &index::SKIP.iter().map(|s| s.to_string()).collect::<Vec<_>>(), &AtomicU64::new(0), &AtomicBool::new(false));
    Catalog::new(uuid, name, now(), nodes)
}

#[test]
fn history_ranks_by_frequency_and_recency() {
    let lab = Lab::new("rank");
    let t = now();
    let fresh = lab.dir("Проєкти/Альфатех");
    let old = lab.dir("Архів/Альфатех старий");
    let same_a = lab.dir("Клієнти/Демо А");
    let same_b = lab.dir("Клієнти/Демо Б");
    let mut h = History { visits: vec![
        Visit { path: old.clone(), count: 5, last: t - 20 * 86_400 },
        Visit { path: fresh.clone(), count: 5, last: t - 600 },
        Visit { path: same_b.clone(), count: 3, last: t - 3 * 86_400 },
        Visit { path: same_a.clone(), count: 3, last: t - 1200 },
    ], ..Default::default() };
    // Same frequency, fresher first; same match, more visited + fresher first.
    let j = nav::jump(&mut h, "альфатех", 10, &[], t);
    assert_eq!(j.hits.iter().map(|x| x.path.clone()).collect::<Vec<_>>(), vec![fresh.clone(), old.clone()]);
    assert!(j.hits.iter().all(|x| x.source == "history" && x.state == "here"));
    let j = nav::jump(&mut h, "демо", 10, &[], t);
    assert_eq!(j.hits[0].path, same_a);
    assert_eq!(j.hits[1].path, same_b);
    // Empty query: just the heaviest.
    let j = nav::jump(&mut h, "", 2, &[], t);
    assert_eq!(j.hits.len(), 2);
    assert_eq!(j.hits[0].path, fresh);
    // Heavier weight for a fresher visit of the same count.
    assert!(Visit { path: String::new(), count: 2, last: t }.weight(t) > Visit { path: String::new(), count: 2, last: t - 2 * 86_400 }.weight(t));
    assert!(Visit { path: String::new(), count: 20, last: t }.weight(t) > Visit { path: String::new(), count: 2, last: t }.weight(t));
}

#[test]
fn fuzzy_layout_and_nfd() {
    let lab = Lab::new("fuzzy");
    let t = now();
    let proj = lab.dir("Робота/проєкт Зима");
    let hedgehog = lab.dir("Їжак у тумані");
    let render = lab.dir("Альфатех_рендери");
    let mut h = History::default();
    for p in [&proj, &hedgehog, &render] {
        h.visit(p, t - 100);
    }
    // The same keys typed in the English layout.
    let j = nav::jump(&mut h, "ghj'rn", 10, &[], t);
    assert_eq!(j.hits.first().map(|x| x.path.as_str()), Some(proj.as_str()), "{:?}", j.hits);
    // A query in NFD finds the NFC folder, and an NFD visit is the same history entry.
    let nfd: String = "їжак".nfd().collect();
    assert_ne!(nfd, "їжак");
    let j = nav::jump(&mut h, &nfd, 10, &[], t);
    assert_eq!(j.hits.first().map(|x| x.path.as_str()), Some(hedgehog.as_str()));
    let nfd_path: String = hedgehog.nfd().collect();
    h.visit(&nfd_path, t);
    assert_eq!(h.visits.len(), 3);
    assert_eq!(h.visits.iter().find(|v| v.path == nfd_path).map(|v| v.count), Some(2));
    // Letters in order (subsequence) in the folder name.
    let j = nav::jump(&mut h, "лфтхрнд", 10, &[], t);
    assert_eq!(j.hits.first().map(|x| x.path.as_str()), Some(render.as_str()));
    // Every word must match.
    assert!(nav::jump(&mut h, "альфатех зима", 10, &[], t).hits.is_empty());
}

#[test]
fn history_survives_restart_and_forgets_gone_folders() {
    let lab = Lab::new("persist");
    let file = lab.0.join("history.json");
    let a = lab.dir("Монтаж");
    let b = lab.dir("Монтаж/Зникне");
    let mut h = History::open(&file);
    h.visit(&a, 100);
    h.visit(&a, 200);
    h.visit(&b, 150);
    h.save().unwrap();
    let mut back = History::open(&file);
    assert_eq!(back.visits.len(), 2);
    assert_eq!(back.visits.iter().find(|v| v.path == a).map(|v| (v.count, v.last)), Some((2, 200)));
    // A folder gone from a plugged-in disk: not shown, dropped from the history file.
    fs::remove_dir_all(&b).unwrap();
    let mac = vol("MAC", "Macintosh HD", "/", false, true);
    let j = nav::jump(&mut back, "", 10, std::slice::from_ref(&mac), 300);
    assert_eq!(j.hits.len(), 1);
    assert_eq!(j.forgotten, 1);
    assert_eq!(History::open(&file).visits.len(), 1);
}

#[test]
fn unplugged_disk_is_in_the_drawer() {
    let lab = Lab::new("drawer");
    let mount = lab.0.join("Volumes/KINGSTON").to_string_lossy().into_owned();
    let vols = vec![vol("MAC", "Macintosh HD", "/", false, true), vol("K-1", "KINGSTON", &mount, true, false)];
    let mut h = History::default();
    h.visit(&format!("{mount}/PROJECTS/Альфатех"), now());
    let j = nav::jump(&mut h, "альфа", 10, &vols, now());
    assert_eq!(j.hits.len(), 1);
    assert_eq!(j.hits[0].state, "drawer");
    assert_eq!(j.hits[0].volume, "KINGSTON");
    assert_eq!(j.forgotten, 0);
    assert_eq!(nav::where_is("/Volumes/НемаТакогоДиска-T13/тека", &[]).0, "drawer");
}

#[test]
fn few_history_hits_are_topped_up_from_catalogs() {
    init_index();
    let lab = Lab::new("catalog");
    let root = lab.dir("ДискT13");
    lab.dir("ДискT13/Монтаж_зимаT13/Чернетки");
    lab.dir("ДискT13/Інше/Монтаж_зимаT13 копія");
    index::insert(catalog("T13-CAT", "ТЕСТДИСК", &root));
    let mut h = History::default();
    let j = nav::jump(&mut h, "монтаж_зимаt13", 10, &[], now());
    assert_eq!(j.hits.len(), 3, "{:?}", j.hits);
    assert!(j.hits.iter().all(|x| x.source == "catalog" && x.state == "here" && x.volume == "ТЕСТДИСК"));
    // Prefix match in the name and a shorter path first; a match only in the path (a subfolder) last.
    assert!(j.hits[0].path.ends_with("Монтаж_зимаT13"));
    assert!(j.hits[1].path.ends_with("Монтаж_зимаT13 копія"));
    assert!(j.hits[2].path.ends_with("Чернетки"));
    // A folder already in the history is not repeated from the catalog.
    let first = j.hits[0].path.clone();
    h.visit(&first, now());
    let j = nav::jump(&mut h, "монтаж_зимаt13", 10, &[], now());
    assert_eq!(j.hits.iter().filter(|x| x.path == first).count(), 1);
    assert_eq!(j.hits[0].source, "history");
}

#[test]
fn day_ranges() {
    // Friday 2026-12-04, Kyiv winter time (UTC+2).
    let off = 7200;
    let day = 20_791; // days from 1970-01-01 to 2026-12-04
    assert_eq!(rlcore::assistant::days_from_civil(Ymd(2026, 12, 4)), day);
    assert_eq!(nav::range("today", Ymd(2026, 12, 4), off), (day * 86_400 - off, 0));
    assert_eq!(nav::range("yesterday", Ymd(2026, 12, 4), off), ((day - 1) * 86_400 - off, day * 86_400 - off));
    // The week starts on Monday 2026-11-30.
    assert_eq!(nav::range("week", Ymd(2026, 12, 4), off), ((day - 4) * 86_400 - off, 0));
    assert_eq!(nav::range("week", Ymd(2026, 11, 30), off).0, (day - 4) * 86_400 - off);
}

#[test]
fn service_files_are_not_changes() {
    for p in ["/a/.DS_Store", "/Users/s/Library/Caches/x", "/p/target/debug/y", "/p/node_modules/z.js", "/p/Caches/c", "/p/.hidden/f",
              "/p/Тека.app/Contents/x", "/p/a.part", "/p/.rlconv-1/x.jpg", "/p/cache/x", "/Volumes/K/CacheClip/a/Sequence/1.dpx"] {
        assert!(nav::is_service(p), "{p}");
    }
    for p in ["/Users/s/Documents/Звіт.pdf", "/Volumes/KINGSTON/PROJECTS/Альфатех/кадр.mov", "/p/build/звіт.txt"] {
        assert!(!nav::is_service(p), "{p}");
    }
}

#[test]
fn what_changed_on_a_test_catalog() {
    init_index();
    let lab = Lab::new("changed");
    let (today, off) = local_today();
    let (start, _) = nav::range("today", today, off);
    let t = now().max(start + 60);
    let root = lab.dir("Диск");
    let mut want = vec![
        lab.file("Диск/Звіти/звіт.pdf", t - 30),
        lab.file("Диск/Звіти/таблиця.xlsx", t - 20),
        lab.file("Диск/Фото/кадр.jpg", t - 10),
    ];
    for junk in ["Диск/Звіти/.DS_Store", "Диск/Library/Prefs/x.plist", "Диск/code/target/debug/app", "Диск/code/node_modules/z.js",
                 "Диск/Caches/c.db", "Диск/.приховане/f.txt", "Диск/Звіти/~$звіт.docx"] {
        lab.file(junk, t - 5);
    }
    let yesterday = lab.file("Диск/Звіти/вчорашній.txt", start - 3600);
    let cat = Arc::new(catalog("T13-CH", "ТЕСТ", &root));
    let ch = nav::changed(std::slice::from_ref(&cat), start, 0, &[], &[]);
    let mut got: Vec<String> = ch.groups.iter().flat_map(|g| g.files.iter().map(|f| f.path.clone())).collect();
    got.sort();
    want.sort();
    assert_eq!(got, want);
    assert_eq!(ch.total, 3);
    assert_eq!(ch.disks, 1);
    // Groups by disk and folder, with counts; newest group first.
    assert_eq!(ch.groups.len(), 2);
    assert!(ch.groups[0].folder.ends_with("Фото") && ch.groups[0].count == 1);
    assert!(ch.groups[1].folder.ends_with("Звіти") && ch.groups[1].count == 2 && ch.groups[1].volume == "ТЕСТ");
    assert!(ch.groups[1].files[0].name == "таблиця.xlsx");
    // Yesterday only.
    let (yf, yt) = nav::range("yesterday", today, off);
    let y = nav::changed(std::slice::from_ref(&cat), yf, yt, &[], &[]);
    assert_eq!(y.groups.iter().flat_map(|g| g.files.iter().map(|f| f.path.clone())).collect::<Vec<_>>(), vec![yesterday.clone()]);
    // Live changes: a file made after the catalog, counted once even if the catalog also has it.
    let live = lab.file("Диск/Нове/щойно.txt", t);
    let l = nav::changed(std::slice::from_ref(&cat), start, 0, &[], &[live.clone(), want[0].clone(), format!("{root}/Library/x")]);
    assert_eq!(l.total, 4);
    assert!(l.groups.iter().any(|g| g.files.iter().any(|f| f.path == live)));
    // An unplugged disk's catalog is left out.
    let off_vol = vol("T13-CH", "ТЕСТ", &root, true, false);
    assert_eq!(nav::changed(&[cat], start, 0, &[off_vol], &[]).total, 0);
}

#[test]
fn shelf_keeps_references_and_survives_restart() {
    let lab = Lab::new("shelf");
    let file = lab.0.join("shelf.json");
    let a = lab.file("Мак/кадр.jpg", now());
    let b = lab.file("Мак/звіт.pdf", now());
    let folder = lab.dir("Мак/Тека");
    let mut s = Shelf::open(&file);
    let add = |p: &str| Add { path: p.into(), ..Default::default() };
    assert_eq!(s.add(&[add(&a), add(&b), add(&folder)], &[], 1), 3);
    // Repeats (also in NFD) are not added.
    let nfd: String = a.nfd().collect();
    assert_eq!(s.add(&[add(&a), add(&nfd)], &[], 2), 0);
    s.save().unwrap();
    let mut back = Shelf::open(&file);
    assert_eq!(back.items.len(), 3);
    assert_eq!(back.items[0].name, "кадр.jpg");
    assert!(back.items[2].is_dir);
    // Nothing moved: the files are where they were.
    assert!(Path::new(&a).exists() && Path::new(&b).exists());
    assert_eq!(back.remove(std::slice::from_ref(&b)), 1);
    let st = back.state(&[]);
    assert_eq!((st.here, st.drawer, st.gone), (2, 0, 0));
    // A file that vanished from a plugged-in disk.
    fs::remove_file(&a).unwrap();
    assert_eq!(back.state(&[]).gone, 1);
    // Moved by some job: the reference follows; the shelf's own «move here» drops it.
    let moved = lab.file("Інше/тека.jpg", now());
    assert_eq!(back.moved(&[(folder.clone(), moved.clone())], false), 1);
    assert!(back.items.iter().any(|i| i.path == moved));
    assert_eq!(back.moved(&[(moved.clone(), "/x".into())], true), 1);
}

#[test]
fn shelf_with_an_unplugged_disk_waits_for_it() {
    let lab = Lab::new("shelf-drawer");
    let mac = lab.dir("Мак");
    let mount = lab.0.join("Volumes/KINGSTON").to_string_lossy().into_owned();
    let vols = vec![vol("MAC", "Macintosh HD", &mac, false, true), vol("K-T13", "KINGSTON", &mount, true, false)];
    let here = lab.file("Мак/кадр.jpg", now());
    let away = format!("{mount}/PROJECTS/кліп.mov");
    let mut s = Shelf::default();
    // From the search: the hit knows its disk even though the disk is unplugged.
    s.add(&[Add { path: here.clone(), ..Default::default() }, Add { path: away.clone(), uuid: "K-T13".into(), volume: "KINGSTON".into(), size: 5_000_000, is_dir: false }], &vols, 1);
    let st = s.state(&vols);
    assert_eq!((st.here, st.drawer), (1, 1));
    let row = st.rows.iter().find(|r| r.item.path == away).unwrap();
    assert_eq!((row.state.as_str(), row.item.volume.as_str(), row.item.vol.as_str(), row.item.size), ("drawer", "KINGSTON", "K-T13", 5_000_000));
    // «Перенести все сюди» → the plugged-in file goes now, the unplugged one becomes a T9 job that waits for KINGSTON.
    let dest = lab.dir("Мак/Збірка");
    let mut q = Queue::open(&lab.0.join("pending.json"));
    let srcs: Vec<PathBuf> = s.items.iter().map(|i| PathBuf::from(&i.path)).collect();
    let added = q.add(Kind::Move, &srcs, Path::new(&dest), &vols).unwrap();
    assert_eq!(added.now, vec![here.clone()]);
    let task = added.task.expect("waits for the disk");
    assert!(task.needs.iter().any(|n| n.key == "K-T13"), "{:?}", task.needs);
    assert!(Path::new(&here).exists(), "nothing moved by queueing");
    // Plugged back in: no longer in the drawer.
    fs::create_dir_all(format!("{mount}/PROJECTS")).unwrap();
    fs::write(&away, b"x").unwrap();
    let mut on = vols.clone();
    on[1].online = true;
    assert_eq!(s.state(&on).here, 2);
}

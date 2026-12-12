// T26: розвантаження картки — only clips, flat + «фото», xxHash64 read-back, history, name clashes, safe to format.
use rlcore::offload::{self, Xxh64};
use rlcore::ops;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

// Hooks (corrupt, free space) are global: tests that use them run one at a time.
static SERIAL: Mutex<()> = Mutex::new(());

struct Tmp(PathBuf);
impl Drop for Tmp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn tmp(tag: &str) -> Tmp {
    let p = std::env::temp_dir().join(format!("rl-t26-{tag}-{}-{:?}", std::process::id(), std::thread::current().id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    Tmp(p)
}
fn put(p: &Path, size: usize, seed: u8) {
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    let data: Vec<u8> = (0..size).map(|i| (i as u8).wrapping_mul(31).wrapping_add(seed)).collect();
    fs::write(p, data).unwrap();
}
fn sony(root: &Path) {
    put(&root.join("PRIVATE/M4ROOT/CLIP/C0001.MP4"), 300_000, 1);
    put(&root.join("PRIVATE/M4ROOT/CLIP/C0001M01.XML"), 900, 2);
    put(&root.join("PRIVATE/M4ROOT/CLIP/C0002.MP4"), 250_000, 3);
    put(&root.join("PRIVATE/M4ROOT/SUB/C0001S03.MP4"), 40_000, 4);
    put(&root.join("PRIVATE/M4ROOT/THMBNL/C0001T01.JPG"), 9_000, 5);
    put(&root.join("PRIVATE/M4ROOT/MEDIAPRO.XML"), 3_000, 6);
    put(&root.join("PRIVATE/M4ROOT/STATUS.BIN"), 512, 7);
    put(&root.join("DCIM/100MSDCF/DSC00001.JPG"), 60_000, 8);
    put(&root.join("DCIM/100MSDCF/DSC00001.ARW"), 120_000, 9);
    put(&root.join("DCIM/101MSDCF/DSC00001.JPG"), 61_000, 10);
}
fn files(dir: &Path) -> Vec<String> {
    let mut v = Vec::new();
    fn go(base: &Path, d: &Path, v: &mut Vec<String>) {
        for e in fs::read_dir(d).unwrap().flatten() {
            if e.path().is_dir() { go(base, &e.path(), v) } else { v.push(e.path().strip_prefix(base).unwrap().to_string_lossy().into_owned()) }
        }
    }
    if dir.exists() { go(dir, dir, &mut v) }
    v.sort();
    v
}
fn card_sums(root: &Path) -> Vec<(String, u64)> {
    files(root).into_iter().map(|f| { let h = offload::xxh64(&fs::read(root.join(&f)).unwrap()); (f, h) }).collect()
}
fn go(root: &Path, dest: &Path, hist: &Path) -> offload::Report {
    let (_, job) = ops::register_job();
    offload::run(&job, root, dest, "card-1", hist)
}

#[test]
fn xxh64_reference_values() {
    assert_eq!(offload::xxh64(b""), 0xEF46DB3751D8E999);
    assert_eq!(offload::xxh64(b"abc"), 0x44BC2CF5AD770999);
    // Streaming in odd pieces gives the one-shot value (1 MB).
    let big: Vec<u8> = (0..1_048_576u32).map(|i| (i.wrapping_mul(2654435761) >> 13) as u8).collect();
    let one = offload::xxh64(&big);
    let mut x = Xxh64::default();
    for c in big.chunks(7919) { x.update(c) }
    assert_eq!(x.digest(), one);
    let mut y = Xxh64::default();
    for c in big.chunks(1) .take(100) { y.update(c) }
    y.update(&big[100..]);
    assert_eq!(y.digest(), one);
}

#[test]
fn sony_only_clips_flat_photos_in_foto() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("sony");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    sony(&card);
    let c = offload::scan(&card, "card-1").unwrap();
    assert!(c.is_card);
    assert_eq!(c.camera, "Sony");
    assert_eq!((c.videos, c.photos), (2, 3));
    let before = card_sums(&card);
    let r = go(&card, &dest, &hist);
    assert!(r.safe_to_format, "{r:?}");
    assert_eq!(r.copied, 5);
    assert_eq!(files(&dest), vec!["C0001.MP4", "C0002.MP4", "фото/DSC00001 2.JPG", "фото/DSC00001.ARW", "фото/DSC00001.JPG"]);
    assert_eq!(fs::read(dest.join("C0001.MP4")).unwrap(), fs::read(card.join("PRIVATE/M4ROOT/CLIP/C0001.MP4")).unwrap());
    // Both same-named photos are there, each with its own content.
    let a = fs::read(dest.join("фото/DSC00001.JPG")).unwrap();
    let b = fs::read(dest.join("фото/DSC00001 2.JPG")).unwrap();
    assert_ne!(a, b);
    assert_eq!(card_sums(&card), before, "картка не змінюється");
}

#[test]
fn dates_kept() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("dates");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    put(&card.join("DCIM/100MEDIA/DJI_0001.MP4"), 50_000, 1);
    let when = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_796_000_000);
    fs::File::options().write(true).open(card.join("DCIM/100MEDIA/DJI_0001.MP4")).unwrap().set_modified(when).unwrap();
    go(&card, &dest, &hist);
    assert_eq!(fs::metadata(dest.join("DJI_0001.MP4")).unwrap().modified().unwrap(), when);
}

#[test]
fn dji_and_insta360_skip_proxies() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("dji");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    put(&card.join("DCIM/100MEDIA/DJI_0001.MP4"), 80_000, 1);
    put(&card.join("DCIM/100MEDIA/DJI_0001.LRV"), 9_000, 2);
    put(&card.join("DCIM/100MEDIA/DJI_0001.SRT"), 900, 3);
    put(&card.join("DCIM/100MEDIA/DJI_0002.JPG"), 20_000, 4);
    put(&card.join("DCIM/100MEDIA/DJI_0002.DNG"), 30_000, 5);
    put(&card.join("MISC/THM/100/DJI_0001.JPG"), 3_000, 6);
    put(&card.join("DCIM/Camera01/VID_20261206_101010_00_001.insv"), 40_000, 7);
    put(&card.join("DCIM/Camera01/LRV_20261206_101010_01_001.insv"), 4_000, 8);
    put(&card.join("DCIM/Camera01/IMG_20261206_101500_00_002.insp"), 9_000, 9);
    put(&card.join("DCIM/Camera01/.hidden.mp4"), 1_000, 10);
    put(&card.join("DCIM/Camera01/EMPTY.MP4"), 0, 0);
    let r = go(&card, &dest, &hist);
    assert!(r.safe_to_format);
    assert_eq!(files(&dest), vec!["DJI_0001.MP4", "VID_20261206_101010_00_001.insv", "фото/DJI_0002.DNG", "фото/DJI_0002.JPG", "фото/IMG_20261206_101500_00_002.insp"]);
    assert_eq!(offload::scan(&card, "x").unwrap().camera, "DJI");
}

#[test]
fn no_photo_folder_without_photos() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("nophoto");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    put(&card.join("PRIVATE/M4ROOT/CLIP/C0001.MP4"), 10_000, 1);
    go(&card, &dest, &hist);
    assert!(!dest.join("фото").exists());
}

#[test]
fn second_run_copies_nothing_and_history_knows_other_folder() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("again");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    sony(&card);
    go(&card, &dest, &hist);
    let p = offload::plan(&card, &dest, "card-1", &hist).unwrap();
    assert_eq!((p.to_copy, p.to_check, p.before), (0, 0, 5));
    // Into another folder: the history knows where it already went.
    let other = t.0.join("other");
    let p2 = offload::plan(&card, &other, "card-1", &hist).unwrap();
    assert_eq!(p2.to_copy, 0);
    assert_eq!(p2.before_dirs, vec![dest.to_string_lossy().into_owned()]);
    // The banner without a folder: nothing new.
    let p3 = offload::plan(&card, Path::new(""), "card-1", &hist).unwrap();
    assert_eq!(p3.to_copy, 0);
    let r = go(&card, &other, &hist);
    assert_eq!((r.copied, r.before), (0, 5));
    assert!(r.safe_to_format);
    assert!(!other.exists() || files(&other).is_empty());
    // A new clip later: only it.
    put(&card.join("PRIVATE/M4ROOT/CLIP/C0003.MP4"), 20_000, 11);
    let r = go(&card, &dest, &hist);
    assert_eq!((r.copied, r.before), (1, 5));
    // History forgets a clip whose copy was deleted: it is offered again.
    fs::remove_file(dest.join("C0002.MP4")).unwrap();
    let p = offload::plan(&card, &dest, "card-1", &hist).unwrap();
    assert_eq!(p.to_copy, 1);
}

#[test]
fn equal_file_in_folder_is_kept_different_gets_new_name() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("clash");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    put(&card.join("PRIVATE/M4ROOT/CLIP/C0001.MP4"), 50_000, 1);
    put(&card.join("PRIVATE/M4ROOT/CLIP/C0002.MP4"), 40_000, 2);
    // Copied earlier by hand (no history): same content.
    put(&dest.join("C0001.MP4"), 50_000, 1);
    // Sony started numbering again: same name, other shot, same size even.
    put(&dest.join("C0002.MP4"), 40_000, 99);
    let p = offload::plan(&card, &dest, "card-1", &hist).unwrap();
    assert_eq!(p.to_check, 2);
    let r = go(&card, &dest, &hist);
    assert_eq!((r.exists, r.copied), (1, 1));
    assert_eq!(files(&dest), vec!["C0001.MP4", "C0002 2.MP4", "C0002.MP4"]);
    assert_eq!(fs::read(dest.join("C0002.MP4")).unwrap()[0], 99u8.wrapping_add(0), "чужий файл не перезаписано");
    assert!(r.safe_to_format);
    // Different size, same name.
    let t2 = tmp("clash2");
    let (card2, dest2) = (t2.0.join("card"), t2.0.join("dest"));
    put(&card2.join("PRIVATE/M4ROOT/CLIP/C0001.MP4"), 50_000, 1);
    put(&dest2.join("C0001.MP4"), 7_000, 5);
    let r = go(&card2, &dest2, &t2.0.join("h.json"));
    assert_eq!(files(&dest2), vec!["C0001 2.MP4", "C0001.MP4"]);
    assert_eq!(r.copied, 1);
}

#[test]
fn corrupt_copy_is_caught() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("corrupt");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    sony(&card);
    // Once: the retry fixes it.
    offload::set_corrupt_hook(Some(("C0001.MP4".into(), 1)));
    let r = go(&card, &dest, &hist);
    assert!(r.safe_to_format, "{r:?}");
    assert_eq!(fs::read(dest.join("C0001.MP4")).unwrap(), fs::read(card.join("PRIVATE/M4ROOT/CLIP/C0001.MP4")).unwrap());
    // Every time: failed, nothing left behind, not safe to format.
    let t2 = tmp("corrupt2");
    let (dest2, hist2) = (t2.0.join("dest"), t2.0.join("h.json"));
    offload::set_corrupt_hook(Some(("C0002.MP4".into(), 9)));
    let r = go(&card, &dest2, &hist2);
    offload::set_corrupt_hook(None);
    assert_eq!(r.failed, 1);
    assert!(!r.safe_to_format);
    let bad = r.items.iter().find(|i| i.name == "C0002.MP4").unwrap();
    assert!(bad.error.as_deref().unwrap_or("").contains("хеш"));
    assert!(!dest2.join("C0002.MP4").exists());
    assert!(files(&dest2).iter().all(|f| !f.contains(".rloffload-")));
    // And it is offered again next time.
    assert_eq!(offload::plan(&card, &dest2, "card-1", &hist2).unwrap().to_copy, 1);
}

#[test]
fn stop_leaves_no_part() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("stop");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    sony(&card);
    let (id, job) = ops::register_job();
    ops::cancel_job(id);
    let r = offload::run(&job, &card, &dest, "card-1", &hist);
    assert!(r.cancelled);
    assert!(!r.safe_to_format);
    assert_eq!(r.skipped, 5);
    assert!(files(&dest).iter().all(|f| !f.contains(".rloffload-")));
}

#[test]
fn not_enough_space_refused() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("space");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    sony(&card);
    offload::set_free_override(Some(1000));
    let p = offload::plan(&card, &dest, "card-1", &hist).unwrap();
    let s = offload::start(card.clone(), dest.clone(), "card-1".into(), hist.clone());
    let r = go(&card, &dest, &hist);
    offload::set_free_override(None);
    assert!(!p.enough);
    assert!(s.is_err() && s.unwrap_err().contains("місця"));
    assert!(r.error.unwrap().contains("місця"));
    assert!(!dest.exists());
}

#[test]
fn dest_on_card_refused_and_mute() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("oncard");
    let (card, hist) = (t.0.join("card"), t.0.join("h.json"));
    sony(&card);
    assert!(offload::plan(&card, &card.join("x"), "card-1", &hist).is_err());
    offload::mute(&hist, "card-1", true).unwrap();
    assert!(offload::plan(&card, Path::new(""), "card-1", &hist).unwrap().muted);
    offload::mute(&hist, "card-1", false).unwrap();
    assert!(!offload::plan(&card, Path::new(""), "card-1", &hist).unwrap().muted);
}

#[test]
fn flash_drive_without_camera_structure() {
    let t = tmp("flash");
    let card = t.0.join("card");
    put(&card.join("зйомка/день 1/кліп.mov"), 9_000, 1);
    put(&card.join("документ.pdf"), 900, 2);
    let c = offload::scan(&card, "x").unwrap();
    assert!(!c.is_card);
    assert!(c.shallow_media);
    assert_eq!(c.videos, 1);
    let empty = t.0.join("empty");
    put(&empty.join("a/b/c/d/e/deep.mp4"), 100, 1);
    put(&empty.join("doc.txt"), 100, 1);
    assert!(!offload::scan(&empty, "x").unwrap().shallow_media);
}

#[test]
fn job_thread_report_ready_when_done() {
    let _g = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let t = tmp("thread");
    let (card, dest, hist) = (t.0.join("card"), t.0.join("dest"), t.0.join("h.json"));
    sony(&card);
    let id = offload::start(card.clone(), dest.clone(), "card-1".into(), hist.clone()).unwrap();
    for _ in 0..500 {
        let s = ops::get_job(id).unwrap().status();
        if s.state == "done" || s.state == "failed" {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert_eq!(ops::get_job(id).unwrap().status().state, "done");
    let r = offload::report(id).expect("звіт є, щойно завдання закінчилось");
    assert!(r.safe_to_format);
    assert!(ops::jobs_on(&card).is_empty());
    assert_eq!(offload::load(&hist).recent, vec![dest.to_string_lossy().into_owned()]);
}

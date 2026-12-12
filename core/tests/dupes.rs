use rlcore::dupes::{self, Cache, Place, Progress};
use rlcore::index::{self, Catalog, Node};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

const NO: u32 = u32::MAX;

/// Deterministic bytes, different for every seed.
fn bytes(seed: u64, len: usize) -> Vec<u8> {
    let mut x = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}

fn put(root: &Path, rel: &str, data: &[u8]) {
    let p = root.join(rel);
    fs::create_dir_all(p.parent().unwrap()).unwrap();
    fs::write(p, data).unwrap();
}

/// A throwaway test folder:
///   a/копія.bin, b/копія.bin, c/інша назва.bin — the same 300 000 bytes (real copies)
///   .сховане/копія.bin                         — the same, but hidden: skipped
///   d/шум1.bin, d/шум2.bin                     — same size, different content
///   e/кінець1.bin, e/кінець2.bin               — same start, different last byte
///   f/середина1.bin, f/середина2.bin           — same first and last 64 KB, different middle
///   g/мале1.txt, g/мале2.txt                   — identical but below the threshold
///   h/сирота.mov                               — unique here, its namesake lives on an unplugged disk
fn fixture(tag: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!("rustlift-dupes-{tag}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    let same = bytes(1, 300_000);
    for rel in ["a/копія.bin", "b/копія.bin", "c/інша назва.bin", ".сховане/копія.bin"] {
        put(&root, rel, &same);
    }
    put(&root, "d/шум1.bin", &bytes(2, 300_001));
    put(&root, "d/шум2.bin", &bytes(3, 300_001));
    let mut end = bytes(4, 300_002);
    put(&root, "e/кінець1.bin", &end);
    *end.last_mut().unwrap() ^= 0xff;
    put(&root, "e/кінець2.bin", &end);
    let mut mid = bytes(5, 400_000);
    put(&root, "f/середина1.bin", &mid);
    mid[200_000] ^= 0xff;
    put(&root, "f/середина2.bin", &mid);
    put(&root, "g/мале1.txt", &[7u8; 1000]);
    put(&root, "g/мале2.txt", &[7u8; 1000]);
    put(&root, "h/сирота.mov", &bytes(6, 500_000));
    root
}

fn scan(root: &Path) -> Catalog {
    let nodes = index::build(&[root.to_path_buf()], &[], &AtomicU64::new(0), &AtomicBool::new(false));
    Catalog::new("TEST", "ТЕСТ", 1, nodes)
}

/// An unplugged disk named like an archive: a namesake of the copies and of the orphan.
fn unplugged() -> Catalog {
    let nodes = vec![
        Node { parent: NO, is_dir: true, size: 0, mtime: 0, name: "/Volumes/__rustlift_unplugged__".into() },
        Node { parent: 0, is_dir: false, size: 300_000, mtime: 5, name: "копія.bin".into() },
        Node { parent: 0, is_dir: false, size: 500_000, mtime: 5, name: "СИРОТА.mov".into() },
        Node { parent: 0, is_dir: false, size: 777_777, mtime: 5, name: "одинак.mov".into() },
    ];
    Catalog::new("OFF", "Архів 2024", 1, nodes)
}

fn names(g: &dupes::Group) -> Vec<String> {
    let mut v: Vec<String> = g.copies.iter().map(|c| c.name.clone()).collect();
    v.sort();
    v
}

#[test]
fn xxh64_matches_reference() {
    assert_eq!(dupes::xxh64(b""), 0xEF46_DB37_51D8_E999);
    assert_eq!(dupes::xxh64(b"abc"), 0x44BC_2CF5_AD77_0999);
    assert_eq!(dupes::xxh64(b"Nobody inspects the spammish repetition"), 0xFBCE_A83C_8A37_8BF1);
    // Streaming in odd pieces gives the same answer as one call.
    let data = bytes(9, 100_003);
    let mut h = dupes::Xxh64::new(0);
    for piece in data.chunks(37) {
        h.update(piece);
    }
    assert_eq!(h.digest(), dupes::xxh64(&data));
}

#[test]
fn finds_real_copies_only() {
    let root = fixture("real");
    let cat = Arc::new(scan(&root));
    let r = dupes::find(&[cat], 10_000, &mut Cache::memory(), &Progress::default());
    assert!(!r.cancelled);
    assert_eq!(r.group_count, 1, "{:#?}", r.groups);
    let g = &r.groups[0];
    assert!(g.sure);
    assert_eq!(g.size, 300_000);
    assert_eq!(g.copies.len(), 3, "hidden copy must be skipped");
    assert_eq!(names(g), ["копія.bin", "копія.bin", "інша назва.bin"]);
    assert_eq!(g.wasted, 600_000);
    assert_eq!(r.sure_wasted, 600_000);
    assert!(g.copies.iter().all(|c| c.online && c.sure));
    // Noise, different ends and different middles were read but are not duplicates; small files never were.
    assert!(r.candidates >= 9);
    let _ = fs::remove_dir_all(root);
}

#[test]
fn unplugged_disk_gives_probable_copies() {
    let root = fixture("off");
    let cats = vec![Arc::new(scan(&root)), Arc::new(unplugged())];
    let r = dupes::find(&cats, 10_000, &mut Cache::memory(), &Progress::default());
    assert_eq!(r.group_count, 2, "{:#?}", r.groups);
    // The confirmed group takes the archive's namesake as a probable copy and suggests keeping it.
    let g = r.groups.iter().find(|g| g.size == 300_000).unwrap();
    assert!(!g.sure);
    assert_eq!(g.copies.len(), 4);
    assert_eq!(g.copies.iter().filter(|c| c.sure).count(), 3);
    let off = g.copies.iter().find(|c| !c.online).unwrap();
    assert!(!off.sure);
    assert_eq!(off.volume, "Архів 2024");
    assert_eq!(g.copies[g.keep].volume, "Архів 2024");
    assert_eq!(g.why, "на архівному диску");
    // The orphan and its namesake (other case) on the unplugged disk: probable only.
    let p = r.groups.iter().find(|g| g.size == 500_000).unwrap();
    assert!(!p.sure && p.hash.is_empty());
    assert_eq!(p.copies.len(), 2);
    assert!(p.copies.iter().all(|c| !c.sure));
    assert_eq!(r.sure_wasted, 600_000);
    assert_eq!(r.wasted, 300_000 * 3 + 500_000);
    let _ = fs::remove_dir_all(root);
}

#[test]
fn threshold_keeps_small_files_out_and_in() {
    let root = fixture("small");
    let cat = Arc::new(scan(&root));
    let r = dupes::find(std::slice::from_ref(&cat), 10_000, &mut Cache::memory(), &Progress::default());
    assert!(r.groups.iter().all(|g| g.size >= 10_000));
    let r = dupes::find(&[cat], 1, &mut Cache::memory(), &Progress::default());
    assert!(r.groups.iter().any(|g| g.size == 1000 && g.sure && g.copies.len() == 2));
    let _ = fs::remove_dir_all(root);
}

#[test]
fn cache_skips_reading_again() {
    let root = fixture("cache");
    let file = root.with_extension("cache.json");
    let cat = Arc::new(scan(&root));
    let mut c1 = Cache::load(&file);
    let r1 = dupes::find(std::slice::from_ref(&cat), 10_000, &mut c1, &Progress::default());
    assert!(r1.hashed_bytes > 0);
    assert!(file.exists());
    let mut c2 = Cache::load(&file);
    let r2 = dupes::find(&[cat], 10_000, &mut c2, &Progress::default());
    assert_eq!(r2.hashed_bytes, 0, "second run must come from the cache");
    assert!(r2.cache_hits > 0);
    assert_eq!(r2.group_count, r1.group_count);
    assert_eq!(names(&r2.groups[0]), names(&r1.groups[0]));
    // A changed file is read again.
    fs::write(root.join("b/копія.bin"), bytes(7, 300_000)).unwrap();
    let cat = Arc::new(scan(&root));
    let r3 = dupes::find(&[cat], 10_000, &mut Cache::load(&file), &Progress::default());
    assert_eq!(r3.groups[0].copies.len(), 2);
    let _ = fs::remove_dir_all(&root);
    let _ = fs::remove_file(file);
}

#[test]
fn cancel_stops_hashing() {
    let root = fixture("stop");
    let cat = Arc::new(scan(&root));
    let p = Progress::default();
    p.stop.store(true, Ordering::SeqCst);
    let r = dupes::find(&[cat], 10_000, &mut Cache::memory(), &p);
    assert!(r.cancelled);
    assert_eq!(r.hashed_bytes, 0);
    assert!(r.groups.iter().all(|g| !g.sure));
    let _ = fs::remove_dir_all(root);
}

#[test]
fn keep_suggestion() {
    let place = |vol: &str, path: &str, mtime: i64| Place {
        path: path.into(),
        name: "x.mov".into(),
        uuid: "u".into(),
        volume: vol.into(),
        mtime,
        online: true,
        sure: true,
    };
    let c = [place("Macintosh HD", "/Users/s/x.mov", 300), place("KINGSTON", "/Volumes/KINGSTON/a/b/x.mov", 100)];
    assert_eq!(dupes::suggest_keep(&c), (1, "найстаріша"));
    let c = [place("KINGSTON", "/Volumes/KINGSTON/a/b/x.mov", 100), place("Backup T7", "/Volumes/Backup T7/x.mov", 900)];
    assert_eq!(dupes::suggest_keep(&c), (1, "на архівному диску"));
    let c = [place("A", "/Volumes/A/long/path/x.mov", 5), place("B", "/Volumes/B/x.mov", 5)];
    assert_eq!(dupes::suggest_keep(&c), (1, "коротший шлях"));
}

#[test]
fn background_job_reports_progress_and_result() {
    let root = fixture("job");
    index::init(&root.join("no-index"));
    index::insert(scan(&root));
    assert!(dupes::start(0, vec!["TEST".into()], None));
    let until = std::time::Instant::now() + std::time::Duration::from_secs(20);
    while dupes::status().running && std::time::Instant::now() < until {
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    let s = dupes::status();
    assert!(!s.running && s.has_result && s.phase == "done");
    let v = dupes::result_json().unwrap();
    assert!(v["group_count"].as_u64().unwrap() >= 1);
    let _ = fs::remove_dir_all(root);
}

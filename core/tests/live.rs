//! T28: the live layer — a file made after the scan is found at once, a deleted one disappears, a rescan empties the layer.
use rlcore::index::{self, Catalog};
use std::fs;
use std::sync::atomic::{AtomicBool, AtomicU64};

#[test]
fn new_files_are_found_and_deleted_ones_go() {
    let id: String = format!("{:b}", std::process::id()).chars().map(|c| if c == '1' { 'x' } else { 'z' }).collect();
    let base = std::env::temp_dir().join(format!("rllive-{id}"));
    let _ = fs::remove_dir_all(&base);
    let disk = base.join("KINGSTON");
    fs::create_dir_all(disk.join("Проєкт")).unwrap();
    fs::write(disk.join("Проєкт/старий_огляд.mp4"), b"x").unwrap();
    let skip: Vec<String> = index::SKIP.iter().map(|s| s.to_string()).collect();
    let nodes = index::build(std::slice::from_ref(&disk), &skip, &AtomicU64::new(0), &AtomicBool::new(false));
    let cat = Catalog::new("UUID-LIVE", "KINGSTON", 1, nodes);
    fs::create_dir_all(base.join("index")).unwrap();
    cat.save(&base.join("index/UUID-LIVE.rlix")).unwrap();
    index::init(&base.join("index"));

    assert_eq!(index::search("огляд", 50).total, 1);
    assert_eq!(index::search("свіжий", 50).total, 0);

    // A file appears after the scan.
    let fresh = disk.join("Проєкт/свіжий_огляд.mp4");
    fs::write(&fresh, vec![0u8; 5_000]).unwrap();
    assert_eq!(index::live_add(&[fresh.to_string_lossy().into_owned()]), 1);
    let r = index::search("огляд", 50);
    assert_eq!(r.total, 2, "{:?}", r.hits.iter().map(|h| &h.path).collect::<Vec<_>>());
    assert!(r.hits[0].path.ends_with("свіжий_огляд.mp4"), "the fresh one first");
    assert_eq!(r.hits[0].volume, "KINGSTON");
    assert_eq!(r.hits[0].size, 5_000);
    assert_eq!(index::search("свіжий .mp4", 50).total, 1, "filters apply to it too");
    assert_eq!(index::search("свіжий .wav", 50).total, 0);

    // The old one is deleted.
    let old = disk.join("Проєкт/старий_огляд.mp4");
    fs::remove_file(&old).unwrap();
    index::live_add(&[old.to_string_lossy().into_owned()]);
    let r = index::search("огляд", 50);
    assert_eq!(r.total, 1);
    assert!(r.hits[0].path.ends_with("свіжий_огляд.mp4"));

    // Noise is not kept.
    assert_eq!(index::live_add(&[disk.join(".hidden/x.mp4").to_string_lossy().into_owned(), disk.join("Проєкт/._x").to_string_lossy().into_owned()]), 0);

    // A scan that began after these events has them: the layer empties.
    index::live_purge_before(i64::MAX);
    assert_eq!(index::live_count(), 0);
    let _ = fs::remove_dir_all(&base);
}

use rlcore::index::{self, Catalog, Node};
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64};

fn tmp(tag: &str) -> PathBuf {
    // The pid is written with x/z only: digits in the temp path once matched the test's own «512» (flaky FAIL).
    let id: String = format!("{:b}", std::process::id()).chars().map(|c| if c == '1' { 'x' } else { 'z' }).collect();
    let p = std::env::temp_dir().join(format!("rlindex-{}-{}", tag, id));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

fn tree(root: &std::path::Path) {
    let demo = root.join("Демо 2026/Демо 512 АПС");
    fs::create_dir_all(&demo).unwrap();
    fs::create_dir_all(root.join("Демо 2026/.git/objects")).unwrap();
    fs::create_dir_all(root.join("Музика")).unwrap();
    fs::write(demo.join("дрон_склад_01.mp4"), vec![0u8; 3_000_000]).unwrap();
    fs::write(demo.join("дрон_склад_02.MOV"), b"x").unwrap();
    fs::write(demo.join("фото.jpg"), b"x").unwrap();
    fs::write(root.join("Демо 2026/.git/objects/дрон"), b"x").unwrap();
    fs::write(root.join("Музика/Мии\u{0306} трек.wav"), b"x").unwrap(); // NFD "й"
    fs::write(root.join("Музика/drone.wav"), b"x").unwrap();
    fs::write(root.join("Музика/._drone.wav"), b"x").unwrap();
    fs::write(root.join("Музика/.DS_Store"), b"x").unwrap();
}

#[test]
fn scan_save_load_and_search() {
    let base = tmp("scan");
    let disk = base.join("KINGSTON");
    tree(&disk);
    let seen = AtomicU64::new(0);
    let skip: Vec<String> = index::SKIP.iter().map(|s| s.to_string()).collect();
    let nodes = index::build(std::slice::from_ref(&disk), &skip, &seen, &AtomicBool::new(false));
    assert!(nodes.iter().all(|n| n.name != ".git"), "service folders skipped");
    let cat = Catalog::new("UUID-KINGSTON", "KINGSTON", 1, nodes);
    let file = base.join("index/UUID-KINGSTON.rlix");
    cat.save(&file).unwrap();
    // The disk goes into the drawer: the catalog must still answer.
    fs::remove_dir_all(&disk).unwrap();
    let loaded = Catalog::load(&file).unwrap();
    assert_eq!(loaded.nodes.len(), cat.nodes.len());
    index::init(&base.join("index"));

    let r = index::search("дрон", 50);
    let names: Vec<_> = r.hits.iter().map(|h| h.name.as_str()).collect();
    assert_eq!(r.total, 2, "{names:?}");
    assert!(r.hits[0].path.ends_with("Демо 2026/Демо 512 АПС/дрон_склад_01.mp4") || r.hits[0].path.ends_with("дрон_склад_02.MOV"));
    assert_eq!(r.hits[0].volume, "KINGSTON");

    // Word in a folder name + word in the file name.
    assert_eq!(index::search("512 склад", 50).total, 2);
    assert_eq!(index::search("512 фото", 50).total, 1);
    assert_eq!(index::search("512 музика", 50).total, 0);
    // Plain words need the name; with a filter the folder path is enough.
    let r = index::search("512", 50);
    assert!(r.total == 1 && r.hits[0].is_dir, "plain \"512\" finds only the folder itself");
    assert_eq!(index::search("512 .mp4", 50).total, 1);
    assert_eq!(index::search("демо 512 .jpg", 50).total, 1);
    // Wrong keyboard layout: "lhjy" typed on QWERTY means "дрон".
    assert_eq!(index::search("lhjy", 50).total, 2);
    // NFD on disk, NFC typed.
    assert_eq!(index::search("мий трек", 50).total, 1);
    // Filters.
    assert_eq!(index::search("дрон .mov", 50).total, 1);
    assert_eq!(index::search(".wav", 50).total, 2);
    assert_eq!(index::search("дрон >2мб", 50).total, 1);
    assert_eq!(index::search("демо тека", 50).total, 2);
    assert_eq!(index::search("дрон @kingston", 50).total, 2);
    assert_eq!(index::search("дрон @seagate", 50).total, 0);
    // Exact name ranks first.
    let r = index::search("фото", 50);
    assert_eq!(r.hits[0].name, "фото.jpg");
    // Whole word beats a piece of a word.
    let r = index::search("склад", 50);
    assert!(r.hits[0].name.starts_with("дрон_склад"), "{:?}", r.hits.iter().map(|h| &h.name).collect::<Vec<_>>());
}

#[test]
#[ignore = "benchmark: cargo test --release -- --ignored"]
fn search_million_names_fast() {
    let mut nodes = vec![Node { parent: u32::MAX, is_dir: true, size: 0, mtime: 0, name: "/Volumes/BIG".into() }];
    for d in 0..1000u32 {
        nodes.push(Node { parent: 0, is_dir: true, size: 0, mtime: 0, name: format!("Проєкт_{d}") });
    }
    for i in 0..1_000_000u32 {
        nodes.push(Node { parent: 1 + i % 1000, is_dir: false, size: i as u64, mtime: i as i64, name: format!("кліп_{i}_зйомка_A{}.mov", i % 7) });
    }
    index::init(&tmp("bench"));
    index::insert(Catalog::new("BIG", "BIG", 1, nodes));
    let _ = index::search("зйомка", 10); // warm
    let t = std::time::Instant::now();
    let r = index::search("кліп_99999 зйомка проєкт", 50);
    let ms = t.elapsed().as_secs_f64() * 1000.0;
    println!("1 млн назв: {ms:.1} мс, знайдено {}", r.total);
    assert!(r.total >= 1);
    assert!(ms < 50.0, "{ms} мс");
}

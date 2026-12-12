use rlcore::index::{Catalog, Node};
use rlcore::space;
use std::time::Instant;

const NO: u32 = u32::MAX;

fn dir(parent: u32, name: &str) -> Node { Node { parent, is_dir: true, size: 0, mtime: 0, name: name.into() } }
fn file(parent: u32, name: &str, size: u64, mtime: i64) -> Node { Node { parent, is_dir: false, size, mtime, name: name.into() } }

/// /Volumes/KINGSTON
///   PROJECTS/            0
///     Альфатех/           1   дрон.mov 3 ГБ, лого.png 1 МБ
///     Стан/              2   звук.wav 200 МБ
///   архів.zip            600 МБ
///   нотатки.txt          10 КБ
fn kingston() -> Catalog {
    let nodes = vec![
        dir(NO, "/Volumes/KINGSTON"),      // 0
        dir(0, "PROJECTS"),                // 1
        dir(1, "Альфатех"),                 // 2
        dir(1, "Стан"),                    // 3
        file(2, "дрон.mov", 3_000_000_000, 100),
        file(2, "лого.png", 1_000_000, 300),
        file(3, "звук.wav", 200_000_000, 200),
        file(0, "архів.zip", 600_000_000, 50),
        file(0, "нотатки.txt", 10_000, 10),
    ];
    Catalog::new("K-UUID", "KINGSTON", 1, nodes)
}

#[test]
fn folder_sizes_kinds_and_rest() {
    let c = kingston();
    let t = space::tree(&c, "", 10).unwrap();
    assert_eq!(t.root, "/Volumes/KINGSTON");
    assert_eq!(t.path, "/Volumes/KINGSTON");
    assert_eq!(t.size, 3_801_010_000);
    assert_eq!(t.files, 5);
    let names: Vec<_> = t.children.iter().map(|i| i.name.as_str()).collect();
    assert_eq!(names, ["PROJECTS", "архів.zip", "нотатки.txt"]);
    assert_eq!(t.children[0].size, 3_201_000_000);
    assert_eq!(t.children[0].files, 3);
    assert_eq!(t.children[0].mtime, 300);
    assert_eq!(t.children[0].kind, "video");
    assert_eq!(t.children[1].kind, "archive");
    assert_eq!(t.dist.iter().find(|d| d.kind == "audio").unwrap().bytes, 200_000_000);

    // Nested path, NFD input, limit with "ще N".
    let nfd: String = unicode_normalization::UnicodeNormalization::nfd("/Volumes/KINGSTON/PROJECTS/").collect();
    let t = space::tree(&c, &nfd, 1).unwrap();
    assert_eq!(t.path, "/Volumes/KINGSTON/PROJECTS");
    assert_eq!(t.children.len(), 1);
    assert_eq!(t.children[0].name, "Альфатех");
    assert_eq!(t.rest_count, 1);
    assert_eq!(t.rest_size, 200_000_000);
    let t = space::tree(&c, "/Volumes/KINGSTON/PROJECTS/Альфатех", 10).unwrap();
    assert_eq!(t.size, 3_001_000_000);
    let crumbs: Vec<_> = t.crumbs.iter().map(|c| (c.name.as_str(), c.path.as_str())).collect();
    assert_eq!(crumbs, [("PROJECTS", "/Volumes/KINGSTON/PROJECTS"), ("Альфатех", "/Volumes/KINGSTON/PROJECTS/Альфатех")]);
    assert!(space::tree(&c, "/Volumes/KINGSTON/нема", 10).is_err());
}

#[test]
fn catalog_from_file_without_disk() {
    let f = std::env::temp_dir().join(format!("rlspace-{}.rlix", std::process::id()));
    kingston().save(&f).unwrap();
    let c = Catalog::load(&f).unwrap();
    let _ = std::fs::remove_file(&f);
    assert_eq!(space::tree(&c, "/Volumes/KINGSTON/PROJECTS/Стан", 10).unwrap().size, 200_000_000);
}

#[test]
fn advice_for_the_system_disk() {
    let mb = 1_000_000;
    let nodes = vec![
        dir(NO, "/Users/s/Downloads"),        // 0
        dir(NO, "/Applications"),             // 1
        dir(NO, "/Users/s/Documents"),        // 2
        file(0, "зйомка.mov", 900 * mb, 1),
        file(0, "трек.wav", 60 * mb, 1),
        file(0, "дрібне.mp4", 10 * mb, 1),
        file(0, "інсталятор.dmg", 300 * mb, 1),
        file(0, "база.sqlite", 800 * mb, 1),  // not media: stays
        file(0, ".приховане.mov", 500 * mb, 1),
        file(1, "DaVinci.mov", 700 * mb, 1),  // /Applications
        dir(2, ".cache"),                     // 10
        file(10, "кеш.mp4", 400 * mb, 1),
        dir(2, "Фото.photoslibrary"),         // 12
        file(12, "IMG.heic", 200 * mb, 1),
        dir(2, "target"),                     // 14
        file(14, "test.mov", 200 * mb, 1),
        dir(2, "Проєкт"),                     // 16
        file(16, "сцена.blend", 120 * mb, 1),
    ];
    let c = Catalog::new("MAC", "Macintosh HD", 1, nodes);
    let a = space::advice(&c, 50 * mb, 10);
    let names: Vec<_> = a.items.iter().map(|i| i.name.as_str()).collect();
    assert_eq!(names, ["зйомка.mov", "інсталятор.dmg", "сцена.blend", "трек.wav"]);
    assert_eq!(a.count, 4);
    assert_eq!(a.total, 1380 * mb);
    assert_eq!(a.items[0].path, "/Users/s/Downloads/зйомка.mov");
    // Several roots: the top shows each root as a child.
    let t = space::tree(&c, "", 10).unwrap();
    assert_eq!(t.root, "");
    assert_eq!(t.children.len(), 3);
    assert!(t.children.iter().any(|i| i.name == "Downloads" && i.path == "/Users/s/Downloads"));
    let t = space::tree(&c, "/Users/s/Documents/Проєкт", 10).unwrap();
    let crumbs: Vec<_> = t.crumbs.iter().map(|c| c.name.as_str()).collect();
    assert_eq!(crumbs, ["Documents", "Проєкт"]);
}

#[test]
fn bench_million() {
    let mut nodes = Vec::with_capacity(1_000_001);
    nodes.push(dir(NO, "/Volumes/BIG"));
    for d in 0..10_000u32 {
        let di = nodes.len() as u32;
        nodes.push(dir(0, &format!("тека {d}")));
        for f in 0..99u32 {
            nodes.push(file(di, &format!("кліп_{f}.mov"), (f as u64 + 1) * 1000, f as i64));
        }
    }
    let c = Catalog::new("BIG", "BIG", 1, nodes);
    let t0 = Instant::now();
    let t = space::tree(&c, "", 300).unwrap();
    let first = t0.elapsed().as_secs_f64() * 1000.0;
    let t1 = Instant::now();
    let t2 = space::tree(&c, "/Volumes/BIG/тека 777", 300).unwrap();
    let again = t1.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(t.files, 990_000);
    assert_eq!(t2.children.len(), 99);
    println!("замір дерева: 1 млн об'єктів — перший раз {first:.0} мс, повторно {again:.1} мс (ціль ≤ 400 / ≤ 20)");
    if !cfg!(debug_assertions) {
        assert!(first <= 400.0 && again <= 20.0);
    }
}

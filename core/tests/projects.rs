use rlcore::index::{self, Catalog, Node};
use rlcore::projects::{self, Found, Project, Registry};
use std::fs;
use std::path::PathBuf;
use std::sync::Arc;

const NO: u32 = u32::MAX;
fn dir(parent: u32, name: &str, mtime: i64) -> Node { Node { parent, is_dir: true, size: 0, mtime, name: name.into() } }
fn file(parent: u32, name: &str, mtime: i64) -> Node { Node { parent, is_dir: false, size: 10, mtime, name: name.into() } }

fn tmp(tag: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("rlproj-{}-{}", tag, std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

/// KINGSTON catalog: PROJECTS/{Альфатех, BRAVO/{Енерго VR, КМДУ}, ПАУЗА Міні маркет Реклама, АРХІВ/Vino Rosso}
fn kingston() -> Arc<Catalog> {
    let nodes = vec![
        dir(NO, "/Volumes/KINGSTON", 0),             // 0
        dir(0, "PROJECTS", 0),                       // 1
        dir(1, "Альфатех", 0),                        // 2
        dir(1, "BRAVO", 0),                          // 3
        dir(3, "Енерго VR", 0),                        // 4
        dir(3, "КМДУ", 0),                           // 5
        dir(1, "ПАУЗА Міні маркет Реклама", 0),   // 6
        dir(1, "АРХІВ", 0),                          // 7
        dir(7, "Vino Rosso", 0),             // 8
        file(2, "дрон.mov", 1_700_000_000),          // 9
        file(4, "vr.mp4", 1_600_000_000),            // 10
    ];
    Arc::new(Catalog::new("K", "KINGSTON", 1, nodes))
}

#[test]
fn reads_media_paths_from_claude_md() {
    let md = "Медіа: `/Volumes/KINGSTON/PROJECTS/Альфатех/!RENDER/1_DRAFT`.\n\
        Фінал у /Volumes/KINGSTON/PROJECTS/Альфатех/!RENDER/3_FINAL, рефи — «/Volumes/KINGSTON/PROJECTS/BRAVO/Енерго VR/!ASSETS»\n\
        Шаблон: `/Volumes/KINGSTON/PROJECTS/Шаблон проекту 1/` і `/Volumes/KINGSTON/PROJECTS/<Клієнт>/`.\n\
        Парасолька `/Volumes/KINGSTON/PROJECTS/BRAVO/` сама по собі не проєкт. Інше: /Volumes/KINGSTON/PROJECTS/Родовід.\n";
    assert_eq!(
        projects::media_paths(md),
        ["/Volumes/KINGSTON/PROJECTS/Альфатех", "/Volumes/KINGSTON/PROJECTS/BRAVO/Енерго VR", "/Volumes/KINGSTON/PROJECTS/Родовід"]
    );
    // NFD input comes out NFC.
    let nfd: String = unicode_normalization::UnicodeNormalization::nfd("`/Volumes/KINGSTON/PROJECTS/Родина`").collect();
    assert_eq!(projects::media_paths(&nfd), ["/Volumes/KINGSTON/PROJECTS/Родина"]);
}

#[test]
fn resolves_against_catalog_without_disk() {
    let cats = vec![kingston()];
    assert_eq!(projects::resolve(&cats, "/Volumes/KINGSTON/PROJECTS/Альфатех"), Found::Exact("/Volumes/KINGSTON/PROJECTS/Альфатех".into()));
    assert_eq!(projects::resolve(&cats, "/Volumes/KINGSTON/PROJECTS/КМДУ"), Found::Moved("/Volumes/KINGSTON/PROJECTS/BRAVO/КМДУ".into()));
    assert_eq!(projects::resolve(&cats, "/Volumes/KINGSTON/PROJECTS/Міні маркет"), Found::Moved("/Volumes/KINGSTON/PROJECTS/ПАУЗА Міні маркет Реклама".into()));
    assert_eq!(projects::resolve(&cats, "/Volumes/KINGSTON/PROJECTS/Vino Rosso"), Found::Moved("/Volumes/KINGSTON/PROJECTS/АРХІВ/Vino Rosso".into()));
    assert_eq!(projects::resolve(&cats, "/Volumes/KINGSTON/PROJECTS/Зниклий"), Found::Missing);
    assert_eq!(projects::resolve(&cats, "/Volumes/Seagate/PROJECTS/Щось"), Found::Unknown);
}

#[test]
fn discovers_names_merges_and_activity() {
    let root = tmp("disc");
    let mk = |name: &str, md: &str| {
        fs::create_dir_all(root.join(name)).unwrap();
        fs::write(root.join(name).join("CLAUDE.md"), md).unwrap();
    };
    mk("alfatech-marketing-smm", "`/Volumes/KINGSTON/PROJECTS/Альфатех/!RENDER` і ще `/Volumes/KINGSTON/PROJECTS/Альфатех/!FOOTAGE`");
    mk("vibecode", "колись `/Volumes/KINGSTON/PROJECTS/Альфатех/x`");
    mk("charity", "`/Volumes/KINGSTON/PROJECTS/КМДУ` `/Volumes/KINGSTON/PROJECTS/BRAVO/КМДУ` `/Volumes/KINGSTON/PROJECTS/Зниклий`");
    mk("plivka", "# Plivka — клієнтські галереї\nбез медіа");
    mk("vrnow-promo", "# VR Now — промо-ролик 45–50 с");
    mk("vrnow-produkt", "# VR Now — продуктовий ролик");
    mk("dtek", "# CLAUDE.md — Енерго VR (через BRAVO)");
    mk("_зразки", "`/Volumes/KINGSTON/PROJECTS/Альфатех`");
    fs::create_dir_all(root.join("general")).unwrap();
    fs::create_dir_all(root.join("без-claude-md")).unwrap();
    let cats = vec![kingston()];
    let found = projects::discover(&root, &cats);
    let by = |id: &str| found.iter().find(|p| p.id == id).unwrap().clone();
    assert_eq!(found.len(), 7);
    assert_eq!(by("auto:plivka").name, "Plivka");
    assert_eq!(by("auto:dtek").name, "Енерго VR");
    let vr: Vec<String> = ["auto:vrnow-produkt", "auto:vrnow-promo"].iter().map(|i| by(i).name).collect();
    assert!(vr.contains(&"VR Now".to_string()) && vr.iter().any(|n| n.starts_with("VR Now — ")), "{vr:?}");
    let v = by("auto:alfatech-marketing-smm");
    assert_eq!(v.name, "Альфатех");
    assert_eq!(v.folders[1], "/Volumes/KINGSTON/PROJECTS/Альфатех");
    assert_eq!(by("auto:vibecode").name, "vibecode"); // «Альфатех» is taken by the one that mentions it more
    let r = by("auto:charity");
    assert_eq!(r.name, "КМДУ");
    assert_eq!(r.folders.len(), 2, "moved КМДУ and BRAVO/КМДУ are one folder: {:?}", r.folders);
    assert!(r.notes.iter().any(|n| n.contains("переїхала")) && r.notes.iter().any(|n| n.contains("не знайдено")));
    assert_eq!(by("auto:plivka").folders.len(), 1);

    // Merge: user edits stay, removed ones stay removed, new ones come in.
    let mut reg = Registry::default();
    reg.projects.push(Project { id: "auto:alfatech-marketing-smm".into(), name: "Альфатех мій".into(), folders: vec!["/x".into()], ..Default::default() });
    reg.dismissed.push("auto:plivka".into());
    let added = projects::merge(&mut reg, found);
    assert_eq!(added, 5);
    assert_eq!(reg.projects[0].name, "Альфатех мій");
    assert!(!reg.projects.iter().any(|p| p.id == "auto:plivka"));

    // Activity: newest change under the project's folders, from the catalog.
    let act = projects::activity(&reg, &cats);
    assert_eq!(act["auto:vibecode"], 1_700_000_000);
    assert_eq!(act["auto:alfatech-marketing-smm"], 0);
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn first_open_seeds_and_round_trips() {
    let base = tmp("open");
    index::init(&base.join("index"));
    let root = base.join("Projects");
    fs::create_dir_all(root.join("zhk-oblit")).unwrap();
    fs::write(root.join("zhk-oblit/CLAUDE.md"), "`/Volumes/Seagate/PROJECTS/ЖК обліт/`").unwrap();
    let file = base.join("projects.json");
    let l = projects::open(&file, &root, false).unwrap();
    assert_eq!(l.added, 0, "no automatic projects on first start");
    assert!(l.registry.projects.is_empty() && l.registry.favorites.is_none());
    assert_eq!(l.registry.smart.iter().map(|s| (s.name.as_str(), s.query.as_str())).collect::<Vec<_>>(), [("Останні рендери", "рендери")]);
    let l = projects::open(&file, &root, true).unwrap();
    assert_eq!((l.added, l.registry.projects[0].name.as_str()), (1, "ЖК обліт"));
    // Second open reads the file and does not rediscover.
    let mut reg = projects::load(&file).unwrap();
    reg.projects[0].left = vec!["/tmp".into()];
    reg.favorites = Some(vec![projects::Fav { name: "PROJECTS".into(), path: "/Volumes/KINGSTON/PROJECTS".into() }]);
    projects::save(&file, &reg).unwrap();
    let l = projects::open(&file, &root, false).unwrap();
    assert_eq!(l.registry.projects[0].left, ["/tmp"]);
    assert_eq!(l.registry.favorites.as_ref().unwrap()[0].path, "/Volumes/KINGSTON/PROJECTS");
    assert_eq!(projects::open(&file, &root, true).unwrap().added, 0);
    // Old video-only defaults are swapped for the general ones; the user's own smart folder stays.
    let mut reg = projects::load(&file).unwrap();
    reg.smart = vec![
        projects::Smart { id: "default-0".into(), name: "Фінали за 30 днів".into(), query: "3_final відео за останні 30 днів".into(), plan: None },
        projects::Smart { id: "s1".into(), name: "Моє".into(), query: "рахунки".into(), plan: None },
    ];
    projects::save(&file, &reg).unwrap();
    let names: Vec<String> = projects::open(&file, &root, false).unwrap().registry.smart.iter().map(|s| s.name.clone()).collect();
    assert_eq!(names, ["Останні рендери", "Моє"]);
    let _ = fs::remove_dir_all(&base);
}

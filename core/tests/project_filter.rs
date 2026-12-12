//! T8: the project filter — `#альфатех` in search, project names in plain words, several projects, a project with
//! only a text folder, an unplugged disk, unknown names, old plans.
use rlcore::assistant::{self, Plan, Ymd};
use rlcore::index::{self, Catalog, Node};
use rlcore::projects::{self, Project, Registry};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Once;

const NO: u32 = u32::MAX;
const MAC: &str = "/Users/rltest-t8";
const K: &str = "/Volumes/RLTEST_T8_KINGSTON";

fn d(parent: u32, name: &str) -> Node { Node { parent, is_dir: true, size: 0, mtime: 1_700_000_000, name: name.into() } }
fn f(parent: u32, name: &str, mtime: i64) -> Node { Node { parent, is_dir: false, size: 10, mtime, name: name.into() } }

fn tmp(tag: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("rlt8-{}-{}", tag, std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

fn setup() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        index::init(&tmp("index"));
        let mac = vec![
            d(NO, MAC),                     // 0
            d(0, "Documents"),              // 1
            d(1, "Claude"),                 // 2
            d(2, "Projects"),               // 3
            d(3, "alfatech-smm"),            // 4
            f(4, "CLAUDE.md", 10),          // 5
            f(4, "план.pdf", 20),           // 6
            d(3, "stan"),                   // 7
            f(7, "методика.pdf", 30),       // 8
            f(7, "екран.png", 40),          // 9
            d(0, "Downloads"),              // 10
            f(10, "чуже.pdf", 50),          // 11
            f(10, "альфатех_прайс.pdf", 60), // 12: has the name, but lies outside the project
        ];
        index::insert(Catalog::new("T8-MAC", "Macintosh HD", 1, mac));
        let kingston = vec![
            d(NO, K),                        // 0
            d(0, "PROJECTS"),                // 1
            d(1, "Альфатех"),                 // 2
            d(2, "!RENDER"),                 // 3
            d(3, "3_FINAL"),                 // 4
            f(4, "ролик_v3.mp4", 300),       // 5
            d(3, "1_DRAFT"),                 // 6
            f(6, "ролик_v1.mp4", 100),       // 7
            d(2, "docs"),                    // 8
            f(8, "кп.pdf", 200),             // 9
            d(1, "BRAVO"),                   // 10
            d(10, "КМДУ"),                   // 11
            f(11, "сценарій.pdf", 150),      // 12
            d(1, "Маркетинг"),               // 13
            f(13, "обліт.mov", 120),         // 14
            d(1, "Інше"),                    // 15
            f(15, "інше.pdf", 110),          // 16
        ];
        index::insert(Catalog::new("T8-K", "KINGSTON", 1, kingston));
    });
}

fn p(name: &str, folders: &[&str]) -> Project {
    Project { id: format!("t:{name}"), name: name.into(), folders: folders.iter().map(|s| s.to_string()).collect(), ..Default::default() }
}

fn list() -> Vec<Project> {
    vec![
        p("Альфатех", &[&format!("{MAC}/Documents/Claude/Projects/alfatech-smm"), &format!("{K}/PROJECTS/Альфатех")]),
        p("Стан", &[&format!("{MAC}/Documents/Claude/Projects/stan")]),
        p("КМДУ", &[&format!("{K}/PROJECTS/BRAVO/КМДУ")]),
        p("Маркетинг", &[&format!("{K}/PROJECTS/Маркетинг")]),
        p("ЖК обліт", &[&format!("{K}/PROJECTS/ЖК обліт")]),
        p("Настя", &[]),
    ]
}

fn u(q: &str) -> Plan {
    assistant::understand_p(q, Ymd(2026, 12, 4), &["Macintosh HD".into(), "KINGSTON".into()], &list())
}

fn names(q: &str) -> Vec<String> {
    setup();
    let mut v: Vec<String> = assistant::run_with(u(q), 100, &list()).results.hits.into_iter().map(|h| h.name).collect();
    v.sort();
    v
}

#[test]
fn hash_is_fuzzy_and_layout_proof() {
    let l = list();
    let one = |t: &str| projects::find_hash_in(&l, t).map(|p| p.name);
    assert_eq!(one("#альфатех").as_deref(), Some("Альфатех"));
    assert_eq!(one("#аль").as_deref(), Some("Альфатех"), "start of the name");
    assert_eq!(one("#fkm").as_deref(), Some("Альфатех"), "same keys, English layout");
    assert_eq!(one("#альфатх").as_deref(), Some("Альфатех"), "one typo");
    assert_eq!(one("#кмд").as_deref(), Some("КМДУ"));
    assert_eq!(one("#жкобліт").as_deref(), Some("ЖК обліт"), "spaces don't matter");
    assert_eq!(one("#ЖК_обліт").as_deref(), Some("ЖК обліт"));
    assert_eq!(one("#обліт").as_deref(), Some("ЖК обліт"), "start of a word in the name");
    assert_eq!(one("#alfatech").as_deref(), Some("Альфатех"), "folder name works too");
    assert_eq!(one("#в"), None, "one letter is too little");
    assert_eq!(one("#zzzz"), None);
    // The drop-down: everything for a bare #, best first while typing.
    assert_eq!(projects::suggest_in(&l, "#", 10).len(), l.len());
    assert_eq!(projects::suggest_in(&l, "#мар", 10)[0].0.name, "Маркетинг");
}

#[test]
fn names_in_plain_words_with_case_endings() {
    let p = u("фінали альфатеха");
    assert_eq!(p.projects, ["Альфатех"]);
    assert_eq!(p.words, ["final"], "the project's name is not a search word; фінали → final");
    assert!(p.chips.iter().any(|(k, v)| k == "Проєкт" && v == "Альфатех"), "{:?}", p.chips);

    let p = u("рендери для стану");
    assert_eq!((p.projects.clone(), p.kind.as_str()), (vec!["Стан".to_string()], "renders"));
    assert!(p.words.is_empty(), "{:?}", p.words);

    assert_eq!(u("у проєкті маркетинг").projects, ["Маркетинг"]);
    assert_eq!(u("відео маркетингу").projects, ["Маркетинг"]);
    assert_eq!(u("фото насті").projects, ["Настя"]);
    assert_eq!(u("кп альфатехом").projects, ["Альфатех"]);
    assert_eq!(u("жк обліт чернетки").projects, ["ЖК обліт"]);
    assert_eq!(u("жк обліт чернетки").words, ["draft"]);
    assert_eq!(u("проект кмд").projects, ["КМДУ"], "after «проєкт» the name may be short");
    // Not a project: a longer word that only starts the same, or the short name alone.
    assert!(u("станція метро").projects.is_empty());
    assert!(u("жк").projects.is_empty());
    assert!(u("альфатех_ws").projects.is_empty() || u("альфатех_ws").projects == ["Альфатех"]);
}

#[test]
fn several_projects_are_a_union() {
    assert_eq!(names("#альфатех #кмду pdf"), ["кп.pdf", "план.pdf", "сценарій.pdf"]);
    // Without a project the same search sees every pdf.
    assert_eq!(names("pdf").len(), 7);
    // The name outside the project folder doesn't count.
    assert!(!names("#альфатех").contains(&"альфатех_прайс.pdf".to_string()));
}

#[test]
fn project_without_media_folder() {
    assert_eq!(names("#стан"), ["екран.png", "методика.pdf"]);
    assert_eq!(names("pdf для стану"), ["методика.pdf"]);
}

#[test]
fn unplugged_disk_is_searched_from_its_catalog() {
    assert!(!Path::new(K).exists(), "the test disk must not be mounted");
    assert_eq!(names("#маркетинг"), ["обліт.mov"]);
    assert_eq!(names("фінали альфатеха"), ["3_FINAL", "ролик_v3.mp4"], "the folder itself and, through the path, what lies in it");
    assert_eq!(names("чернетки альфатеха відео"), ["ролик_v1.mp4"]);
}

#[test]
fn unknown_project_finds_nothing_and_says_so() {
    setup();
    let a = assistant::run_with(u("#неіснуючий pdf"), 100, &list());
    assert_eq!(a.results.total, 0);
    assert!(a.plan.chips.iter().any(|(k, v)| k == "Проєкт" && v.contains("такого проєкту нема")), "{:?}", a.plan.chips);
}

#[test]
fn purpose_vs_project() {
    let p = u("склади рендери для стану");
    assert_eq!(p.projects, ["Стан"]);
    assert_eq!(p.folder_name, "Зібране_Стан");
    let p = u("склади відео для монтажу");
    assert!(p.projects.is_empty());
    assert_eq!(p.folder_name, "Монтаж");
}

#[test]
fn plans_with_and_without_projects() {
    setup();
    // Old saved plan / Claude without the field.
    let old: Plan = serde_json::from_str(r#"{"words":["кп"],"kind":"pdf"}"#).unwrap();
    assert!(old.projects.is_empty());
    // Claude names a project loosely: the core finds the real one.
    let claude: Plan = serde_json::from_str(r#"{"projects":["альфатех"],"kind":"video","action":"show"}"#).unwrap();
    let a = assistant::run_with(claude, 100, &list());
    assert_eq!(a.plan.projects, ["Альфатех"]);
    let mut got: Vec<String> = a.results.hits.into_iter().map(|h| h.name).collect();
    got.sort();
    assert_eq!(got, ["ролик_v1.mp4", "ролик_v3.mp4"]);
    // Claude keeps the project's name and «фінал» among words: the core drops the one and translates the other.
    let claude: Plan = serde_json::from_str(r#"{"projects":["Альфатех"],"words":["альфатех","фінал"],"kind":"renders"}"#).unwrap();
    let b = assistant::run_with(claude, 100, &list());
    assert_eq!(b.plan.words, ["final"]);
    assert_eq!(b.results.hits.iter().map(|h| h.name.as_str()).collect::<Vec<_>>(), ["ролик_v3.mp4"]);
    // A plan saved in a smart folder keeps the project.
    let back: Plan = serde_json::from_str(&serde_json::to_string(&a.plan).unwrap()).unwrap();
    assert_eq!(back.projects, ["Альфатех"]);
}

#[test]
fn plain_search_and_registry_source() {
    setup();
    // Projects come from the registry file (and CLAUDE.md files in root; none here).
    let dir = tmp("src");
    let reg = Registry { projects: list(), dismissed: vec![], ..Default::default() };
    projects::save(&dir.join("projects.json"), &reg).unwrap();
    fs::create_dir_all(dir.join("Projects")).unwrap();
    projects::set_source(&dir.join("projects.json"), &dir.join("Projects"));
    assert_eq!(projects::for_filter().len(), list().len());
    let mut got: Vec<String> = index::search("#fkm .pdf", 100).hits.into_iter().map(|h| h.name).collect();
    got.sort();
    assert_eq!(got, ["кп.pdf", "план.pdf"]);
    assert_eq!(index::search("#нематакого", 100).total, 0);
    assert_eq!(projects::suggest("#км", 5)[0].0.name, "КМДУ");
}

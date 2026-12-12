use rlcore::{list, ops, volumes};
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

fn tmp(tag: &str) -> PathBuf {
    static N: AtomicU64 = AtomicU64::new(0);
    let p = std::env::temp_dir().join(format!("rlcore-{}-{}-{}", tag, std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

#[test]
fn lists_with_nfc_names_and_natural_order() {
    let d = tmp("list");
    // "й" decomposed (NFD), as macOS writes it on exFAT.
    fs::write(d.join("Мій_кліп_10.mov"), b"x").unwrap();
    fs::write(d.join("Мій_кліп_2.mov"), b"xy").unwrap();
    fs::write(d.join("Мии\u{0306}_нфд.mov"), b"").unwrap();
    fs::write(d.join(".hidden"), b"").unwrap();
    fs::create_dir(d.join("Тека")).unwrap();
    let l = list::list_dir(&d, false).unwrap();
    let names: Vec<_> = l.entries.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names[0], "Тека", "folders first");
    let i2 = names.iter().position(|n| *n == "Мій_кліп_2.mov").unwrap();
    let i10 = names.iter().position(|n| *n == "Мій_кліп_10.mov").unwrap();
    assert!(i2 < i10, "natural sort");
    assert!(names.contains(&"Мий_нфд.mov"), "NFD shown as NFC: {names:?}");
    assert!(!names.contains(&".hidden"));
    assert!(list::list_dir(&d, true).unwrap().entries.iter().any(|e| e.name == ".hidden"));
    assert_eq!(l.entries.iter().find(|e| e.name == "Мій_кліп_2.mov").unwrap().size, 2);
}

#[test]
fn copies_tree_and_resolves_conflicts() {
    let src = tmp("src");
    let dst = tmp("dst");
    let tree = src.join("Зйомка");
    fs::create_dir_all(tree.join("A")).unwrap();
    fs::write(tree.join("A/clip.mov"), vec![7u8; 3_000_000]).unwrap();
    fs::write(tree.join("note.txt"), b"hello").unwrap();
    let job = ops::Job::default();
    ops::run_job(&job, ops::Kind::Copy, std::slice::from_ref(&tree), &dst).unwrap();
    assert_eq!(fs::read(dst.join("Зйомка/A/clip.mov")).unwrap().len(), 3_000_000);
    assert_eq!(fs::read(dst.join("Зйомка/note.txt")).unwrap(), b"hello");
    let st = job.status();
    assert_eq!(st.total_files, 2);
    assert_eq!(st.done_bytes, 3_000_005);
    // Second copy must not overwrite.
    let job2 = ops::Job::default();
    ops::run_job(&job2, ops::Kind::Copy, &[tree.join("note.txt")], &dst).unwrap();
    ops::run_job(&job2, ops::Kind::Copy, &[tree.join("note.txt")], &dst).unwrap();
    assert!(dst.join("note.txt").exists() && dst.join("note 2.txt").exists());
    assert!(src.join("Зйомка").exists(), "copy keeps the source");
}

#[test]
fn moves_and_reports_pairs() {
    let src = tmp("msrc");
    let dst = tmp("mdst");
    fs::write(src.join("a.mov"), b"abc").unwrap();
    let job = ops::Job::default();
    ops::run_job(&job, ops::Kind::Move, &[src.join("a.mov")], &dst).unwrap();
    assert!(!src.join("a.mov").exists());
    assert_eq!(fs::read(dst.join("a.mov")).unwrap(), b"abc");
    let pairs = job.status().pairs;
    assert_eq!(pairs.len(), 1);
    assert!(pairs[0].1.ends_with("a.mov"));
}

#[test]
fn refuses_copy_into_itself() {
    let d = tmp("self");
    fs::create_dir(d.join("X")).unwrap();
    let job = ops::Job::default();
    assert!(ops::run_job(&job, ops::Kind::Copy, &[d.join("X")], &d.join("X")).is_err());
}

#[test]
fn mkdir_and_rename() {
    let d = tmp("names");
    let a = ops::make_dir(&d, "Нова тека").unwrap();
    let b = ops::make_dir(&d, "Нова тека").unwrap();
    assert!(b.ends_with("Нова тека 2"));
    let r = ops::rename(&a, "Монтаж").unwrap();
    assert!(r.ends_with("Монтаж") && r.exists());
    assert!(ops::rename(&r, "a/b").is_err());
    let r2 = ops::rename(&b, "Монтаж").unwrap();
    assert!(r2.ends_with("Монтаж 2"));
}

#[test]
fn remembers_unplugged_disks() {
    let d = tmp("vol");
    let reg = d.join("volumes.json");
    let v = |uuid: &str, name: &str, removable: bool| volumes::Volume {
        uuid: uuid.into(),
        name: name.into(),
        path: format!("/Volumes/{name}"),
        total: 100,
        free: 40,
        fs: "exfat".into(),
        removable,
        online: false,
        last_seen: 0,
        image: false,
    };
    let out = volumes::merge(&reg, vec![v("1", "KINGSTON", true), v("2", "Macintosh HD", false)]).unwrap();
    assert_eq!(out.len(), 2);
    let out = volumes::merge(&reg, vec![v("2", "Macintosh HD", false)]).unwrap();
    let k = out.iter().find(|x| x.name == "KINGSTON").expect("KINGSTON stays known");
    assert!(!k.online && k.last_seen > 0);
}

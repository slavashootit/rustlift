// T11: batch rename and the Windows name fix, on folders the tests make themselves.
use rlcore::{projects, rename};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use unicode_normalization::UnicodeNormalization;

// Tests share the project source (a global); run them one at a time.
static LOCK: Mutex<()> = Mutex::new(());

fn tmp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("rl-rename-{}-{name}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    d
}

fn put(p: &Path, s: &str) -> PathBuf {
    fs::write(p, s).unwrap();
    p.to_path_buf()
}

fn names(d: &Path) -> Vec<String> {
    let mut v: Vec<String> = fs::read_dir(d).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
    v.sort();
    v
}

fn spec(json: &str) -> rename::Spec {
    serde_json::from_str(json).unwrap()
}

fn tool(name: &str) -> String {
    for d in ["/opt/homebrew/bin", "/usr/local/bin"] {
        let p = format!("{d}/{name}");
        if Path::new(&p).exists() {
            return p;
        }
    }
    panic!("немає {name}");
}

/// A photo with EXIF DateTimeOriginal, a clip with a QuickTime date, a text with only a modification date.
fn media_folder(d: &Path) -> (PathBuf, PathBuf, PathBuf) {
    let ff = tool("ffmpeg");
    let photo = d.join("фото.jpg");
    let clip = d.join("кліп.mp4");
    let ok = Command::new(&ff)
        .args(["-v", "error", "-y", "-f", "lavfi", "-i", "color=c=orange:size=64x48", "-frames:v", "1"])
        .arg(&photo)
        .status()
        .unwrap()
        .success();
    assert!(ok);
    let ok = Command::new(tool("exiftool"))
        .args(["-q", "-overwrite_original", "-DateTimeOriginal=2024:05:01 10:20:30"])
        .arg(&photo)
        .status()
        .unwrap()
        .success();
    assert!(ok);
    let ok = Command::new(&ff)
        .args(["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=320x240:rate=25:duration=65", "-c:v", "libx264", "-preset", "ultrafast",
               "-metadata", "creation_time=2023-03-04T05:06:07Z"])
        .arg(&clip)
        .status()
        .unwrap()
        .success();
    assert!(ok);
    let text = put(&d.join("нотатки.txt"), "текст");
    assert!(Command::new("touch").args(["-t", "202201021530.45"]).arg(&text).status().unwrap().success());
    (photo, clip, text)
}

/// 2023-03-04T05:06:07Z in this Mac's local time, the way {дата}/{час} must show it.
fn clip_local() -> String {
    let t: libc::time_t = 1_677_906_367;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::localtime_r(&t, &mut tm) };
    format!("{:04}{:02}{:02}-{:02}{:02}{:02}", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec)
}

#[test]
fn template_tokens_dates_numbers_and_undo() {
    let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let d = tmp("tokens").join("Зйомка");
    fs::create_dir_all(&d).unwrap();
    let (photo, clip, text) = media_folder(&d);
    let before: Vec<Vec<u8>> = [&photo, &clip, &text].iter().map(|p| fs::read(p).unwrap()).collect();
    // A registry with one project that owns this folder: {проєкт}.
    let reg = d.parent().unwrap().join("projects.json");
    let r = projects::Registry {
        projects: vec![projects::Project { id: "t".into(), name: "Тест".into(), folders: vec![d.to_string_lossy().into_owned()], ..Default::default() }],
        ..Default::default()
    };
    projects::save(&reg, &r).unwrap();
    projects::set_source(&reg, &d.join("нема"));

    let paths = vec![text.clone(), clip.clone(), photo.clone()];
    let s = spec(r#"{"template":"{дата}-{час}_{№:3}_{назва}_{тека}_{проєкт}","start":5,"step":5,"date_fmt":"%Y%m%d","time_fmt":"%H%M%S"}"#);
    let p = rename::preview(&paths, &s).unwrap();
    let new: Vec<&str> = p.rows.iter().map(|r| r.new.as_str()).collect();
    assert_eq!(new[0], "20220102-153045_005_нотатки_Зйомка_Тест.txt", "дата зміни для тексту");
    assert_eq!(new[1], format!("{}_010_кліп_Зйомка_Тест.mp4", clip_local()), "QuickTime у місцевому часі");
    assert_eq!(new[2], "20240501-102030_015_фото_Зйомка_Тест.jpg", "EXIF DateTimeOriginal");
    assert_eq!((p.changed, p.conflicts), (3, 0));

    // Order by date taken: text (2022) → clip (2023) → photo (2024), whatever the given order.
    let s2 = spec(r#"{"template":"{№:2} {розмір відео} {тривалість}","order":"shot"}"#);
    let p2 = rename::preview(&[photo.clone(), clip.clone(), text.clone()], &s2).unwrap();
    let got: Vec<(&str, &str)> = p2.rows.iter().map(|r| (r.old.as_str(), r.new.as_str())).collect();
    assert_eq!(got, vec![("нотатки.txt", "01  .txt"), ("кліп.mp4", "02 320x240 1m05s.mp4"), ("фото.jpg", "03  .jpg")]);

    // {розш} in the template: the template is the whole name.
    let p3 = rename::preview(std::slice::from_ref(&text), &spec(r#"{"template":"{назва}-{розш}.bak"}"#)).unwrap();
    assert_eq!(p3.rows[0].new, "нотатки-txt.bak");
    // Unknown token → an error in its row, nothing can run.
    let p4 = rename::preview(std::slice::from_ref(&text), &spec(r#"{"template":"{назва}{щось}"}"#)).unwrap();
    assert_eq!(p4.conflicts, 1);
    assert!(p4.rows[0].error.as_deref().unwrap().contains("невідомий токен {щось}"));

    // Run, then ⌘Z: the same pairs back.
    let pairs = rename::apply(&paths, &s).unwrap();
    assert_eq!(pairs.len(), 3);
    assert!(names(&d).contains(&"20240501-102030_015_фото_Зйомка_Тест.jpg".to_string()));
    let back: Vec<(PathBuf, PathBuf)> = pairs.iter().rev().map(|(a, b)| (b.clone(), a.clone())).collect();
    rename::run_pairs(&back).unwrap();
    assert_eq!(names(&d), vec!["кліп.mp4", "нотатки.txt", "фото.jpg"]);
    let after: Vec<Vec<u8>> = [&photo, &clip, &text].iter().map(|p| fs::read(p).unwrap()).collect();
    assert_eq!(before, after, "вміст байт-у-байт той самий");
    let _ = fs::remove_dir_all(d.parent().unwrap());
}

#[test]
fn conflicts_block_everything() {
    let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let d = tmp("conflicts");
    let a = put(&d.join("a.txt"), "a");
    let b = put(&d.join("b.txt"), "b");
    put(&d.join("зайнято.txt"), "x");
    let nfc: String = "й.txt".nfc().collect();
    put(&d.join(&nfc), "й");
    // Two names the same in the batch.
    let p = rename::preview(&[a.clone(), b.clone()], &spec(r#"{"template":"разом"}"#)).unwrap();
    assert_eq!(p.conflicts, 2);
    assert!(p.rows.iter().all(|r| r.error.as_deref() == Some("така сама назва ще в пачці")));
    // Only the case differs from each other — APFS sees one name.
    let p = rename::preview(&[a.clone(), b.clone()], &spec(r#"{"mode":"replace","find":"^.$","regex":true,"replace":"Q"}"#)).unwrap();
    assert_eq!(p.conflicts, 2);
    // Taken by a file outside the batch, also with another case and as NFD.
    let p = rename::preview(std::slice::from_ref(&a), &spec(r#"{"template":"ЗАЙНЯТО"}"#)).unwrap();
    assert!(p.rows[0].error.as_deref().unwrap().starts_with("зайнято"), "{:?}", p.rows[0].error);
    let nfd: String = "й".nfd().collect();
    let p = rename::preview(std::slice::from_ref(&a), &spec(&format!(r#"{{"template":"{nfd}"}}"#))).unwrap();
    assert!(p.rows[0].error.as_deref().unwrap().starts_with("зайнято"), "NFD проти NFC: {:?}", p.rows[0].error);
    // Forbidden characters and length.
    for t in ["a/b", "a:b", "", ".."] {
        let p = rename::preview(std::slice::from_ref(&a), &spec(&format!(r#"{{"mode":"replace","find":"a","replace":"{t}"}}"#))).unwrap();
        assert_eq!(p.conflicts, 1, "«{t}» має бути конфліктом");
    }
    let long = "ж".repeat(130);
    let p = rename::preview(std::slice::from_ref(&a), &spec(&format!(r#"{{"template":"{long}"}}"#))).unwrap();
    assert!(p.rows[0].error.as_deref().unwrap().contains("255"));
    // A conflict → apply does nothing at all.
    assert!(rename::apply(&[a.clone(), b.clone()], &spec(r#"{"template":"разом"}"#)).is_err());
    assert_eq!(names(&d).len(), 4);
    assert_eq!(fs::read_to_string(&a).unwrap(), "a");
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn swaps_case_only_and_rollback_in_the_middle() {
    let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let d = tmp("swap");
    let a = put(&d.join("a.txt"), "A");
    let b = put(&d.join("b.txt"), "B");
    rename::run_pairs(&[(a.clone(), b.clone()), (b.clone(), a.clone())]).unwrap();
    assert_eq!((fs::read_to_string(&a).unwrap().as_str(), fs::read_to_string(&b).unwrap().as_str()), ("B", "A"), "обмін a↔b");
    // Case only (APFS is case-insensitive): goes through a hidden name.
    let c = put(&d.join("кадр.txt"), "c");
    let pairs = rename::apply(std::slice::from_ref(&c), &spec(r#"{"mode":"case","case":"upper"}"#)).unwrap();
    assert_eq!(pairs[0].1.file_name().unwrap().to_string_lossy(), "КАДР.txt");
    assert!(names(&d).contains(&"КАДР.txt".to_string()));

    // Failing in the middle: the 3rd of 5 is gone by the time we run → nothing stays renamed.
    let e = tmp("rollback");
    let files: Vec<PathBuf> = (1..=5).map(|i| put(&e.join(format!("кадр {i}.txt")), &format!("{i}"))).collect();
    let s = spec(r#"{"template":"знімок_{№:2}"}"#);
    let p = rename::preview(&files, &s).unwrap();
    assert_eq!(p.conflicts, 0);
    fs::remove_file(&files[2]).unwrap();
    let err = rename::apply(&files, &s).unwrap_err();
    assert!(err.contains("усе повернуто"), "{err}");
    assert_eq!(names(&e), vec!["кадр 1.txt", "кадр 2.txt", "кадр 4.txt", "кадр 5.txt"]);
    // A failure in the second step (after every file is already on a hidden name) rolls back too.
    let live: Vec<PathBuf> = [0, 1, 3, 4].iter().map(|&i| files[i].clone()).collect();
    let pairs: Vec<(PathBuf, PathBuf)> = live.iter().enumerate().map(|(i, p)| (p.clone(), e.join(format!("x{i}.txt")))).collect();
    for k in [0, 2, 5, 7] {
        assert!(rename::run_pairs_failing(&pairs, Some(k)).is_err());
        assert_eq!(names(&e), vec!["кадр 1.txt", "кадр 2.txt", "кадр 4.txt", "кадр 5.txt"], "збій на кроці {k}");
    }
    for (i, f) in live.iter().enumerate() {
        assert_eq!(fs::read_to_string(f).unwrap(), ["1", "2", "4", "5"][i]);
    }
    // Never overwrites: a pair onto an existing file outside the batch fails and leaves both.
    let err = rename::run_pairs(&[(live[0].clone(), live[1].clone())]).unwrap_err();
    assert!(err.contains("зайнято"), "{err}");
    assert_eq!(fs::read_to_string(&live[1]).unwrap(), "2");
    let _ = fs::remove_dir_all(&d);
    let _ = fs::remove_dir_all(&e);
}

#[test]
fn simple_modes_and_translit() {
    let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let d = tmp("modes");
    let f = put(&d.join("Відео  з Дрона  ФІНАЛ.mov"), "");
    let one = |j: &str| rename::preview(std::slice::from_ref(&f), &spec(j)).unwrap().rows[0].new.clone();
    assert_eq!(one(r#"{"mode":"replace","find":"дрона","replace":"дрону"}"#), "Відео  з дрону  ФІНАЛ.mov");
    assert_eq!(one(r#"{"mode":"replace","find":"дрона","replace":"дрону","match_case":true}"#), "Відео  з Дрона  ФІНАЛ.mov");
    assert_eq!(one(r#"{"mode":"replace","find":"^(\\S+)\\s+з\\s+(\\S+)","replace":"$2_$1","regex":true}"#), "Дрона_Відео  ФІНАЛ.mov");
    assert!(rename::preview(std::slice::from_ref(&f), &spec(r#"{"mode":"replace","find":"(","regex":true}"#)).unwrap_err().contains("регулярний"));
    assert_eq!(one(r#"{"mode":"case","case":"lower"}"#), "відео  з дрона  фінал.mov");
    assert_eq!(one(r#"{"mode":"case","case":"title"}"#), "Відео  З Дрона  Фінал.mov");
    assert_eq!(one(r#"{"mode":"case","case":"sentence"}"#), "Відео  з дрона  фінал.mov");
    assert_eq!(one(r#"{"mode":"spaces","spaces":"underscore"}"#), "Відео_з_Дрона_ФІНАЛ.mov");
    assert_eq!(one(r#"{"mode":"spaces","spaces":"dash"}"#), "Відео-з-Дрона-ФІНАЛ.mov");
    assert_eq!(one(r#"{"mode":"spaces","spaces":"remove"}"#), "ВідеозДронаФІНАЛ.mov");
    assert_eq!(one(r#"{"mode":"spaces","spaces":"collapse"}"#), "Відео з Дрона ФІНАЛ.mov");
    assert_eq!(one(r#"{"mode":"translit"}"#), "Video  z Drona  FINAL.mov");
    // The examples from the resolution's own table.
    for (ua, lat) in [
        ("Алушта", "Alushta"), ("Борщагівка", "Borshchahivka"), ("Вінниця", "Vinnytsia"), ("Гадяч", "Hadiach"), ("Згорани", "Zghorany"),
        ("Ґалаґан", "Galagan"), ("Дон", "Don"), ("Рівне", "Rivne"), ("Єнакієве", "Yenakiieve"), ("Наєнко", "Naienko"), ("Житомир", "Zhytomyr"),
        ("Закарпаття", "Zakarpattia"), ("Медвин", "Medvyn"), ("Іршава", "Irshava"), ("Їжакевич", "Yizhakevych"), ("Кадиївка", "Kadyivka"),
        ("Йосипівка", "Yosypivka"), ("Стрий", "Stryi"), ("Олексій", "Oleksii"), ("Київ", "Kyiv"), ("Харків", "Kharkiv"), ("Біла Церква", "Bila Tserkva"),
        ("Чернівці", "Chernivtsi"), ("Шостка", "Shostka"), ("Гоща", "Hoshcha"), ("Юрій", "Yurii"), ("Корюківка", "Koriukivka"), ("Яготин", "Yahotyn"),
        ("Ічня", "Ichnia"), ("Знам'янка", "Znamianka"), ("Розгон", "Rozghon"), ("Тарас ШЕВЧЕНКО", "Taras SHEVCHENKO"), ("Щербухи", "Shcherbukhy"),
    ] {
        assert_eq!(rename::translit(ua), lat, "{ua}");
    }
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn windows_fix_report_apply_and_undo() {
    let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let base = tmp("win");
    let root = base.join("Проєкт");
    fs::create_dir_all(&root).unwrap();
    let nfd: String = "йога ї.txt".nfd().collect();
    put(&root.join(&nfd), "nfd");
    put(&root.join("a:b?.txt"), "1");
    put(&root.join("a_b_.txt"), "сусід");
    put(&root.join("con.txt"), "con");
    put(&root.join("ok.txt"), "ok");
    put(&root.join(".DS_Store"), "службове");
    let dotdir = root.join("Тека. ");
    fs::create_dir_all(&dotdir).unwrap();
    put(&dotdir.join("в*середині.txt"), "inner");
    // A path longer than 255 from the selection's folder: the file name can shrink.
    let deep = root.join("a".repeat(100)).join("b".repeat(100));
    fs::create_dir_all(&deep).unwrap();
    put(&deep.join(format!("{}.txt", "c".repeat(80))), "long");
    // Even deeper: shrinking the name to 40 characters isn't enough → only a warning.
    let deeper = deep.join("d".repeat(60));
    fs::create_dir_all(&deeper).unwrap();
    put(&deeper.join(format!("{}.txt", "e".repeat(60))), "warn");

    let scan = rename::win_scan(std::slice::from_ref(&root));
    let by_old = |o: &str| scan.issues.iter().find(|i| i.old == o).unwrap_or_else(|| panic!("нема в звіті: {o}"));
    assert_eq!(by_old(&nfd).new, "йога ї.txt".nfc().collect::<String>());
    assert!(by_old(&nfd).problems[0].starts_with("NFD"));
    assert_eq!(by_old("a:b?.txt").new, "a_b_ (2).txt", "сусід a_b_.txt лишається");
    assert_eq!(by_old("con.txt").new, "con_.txt");
    assert_eq!(by_old("Тека. ").new, "Тека");
    assert_eq!(by_old("в*середині.txt").new, "в_середині.txt");
    let long = by_old(&format!("{}.txt", "c".repeat(80)));
    assert!(long.new.len() < 80 && long.new.ends_with(".txt") && long.warn.is_none(), "{long:?}");
    assert_eq!(rename::win_name(&"я".repeat(300), true).0.encode_utf16().count(), 255);
    let w = by_old(&format!("{}.txt", "e".repeat(60)));
    assert!(w.warn.as_deref().unwrap().contains("скороти назви тек вище"));
    assert_eq!(w.new, w.old);
    assert!(!scan.issues.iter().any(|i| i.old == "ok.txt" || i.old == ".DS_Store" || i.old == "a_b_.txt"));

    // A failure halfway through the fix leaves every name as it was.
    let plan = rename::win_plan(std::slice::from_ref(&root));
    assert!(rename::run_pairs_failing(&plan, Some(plan.len())).is_err());
    assert!(root.join(&nfd).exists() && root.join("a:b?.txt").exists() && dotdir.join("в*середині.txt").exists());

    let pairs = rename::win_apply(std::slice::from_ref(&root)).unwrap();
    assert_eq!(pairs.len(), 6);
    let fixed = root.join("Тека");
    assert_eq!(fs::read_to_string(fixed.join("в_середині.txt")).unwrap(), "inner", "спершу вміст теки, потім сама тека");
    assert_eq!(fs::read_to_string(root.join("a_b_ (2).txt")).unwrap(), "1");
    assert_eq!(fs::read_to_string(root.join("a_b_.txt")).unwrap(), "сусід");
    let listed: Vec<String> = names(&root);
    assert!(listed.contains(&"йога ї.txt".nfc().collect::<String>()), "назва тепер NFC: {listed:?}");
    assert!(rename::win_scan(std::slice::from_ref(&root)).issues.iter().all(|i| i.warn.is_some()), "після лікування лишились лише попередження");

    // ⌘Z: everything back, the NFD name byte-for-byte.
    let back: Vec<(PathBuf, PathBuf)> = pairs.iter().rev().map(|(a, b)| (b.clone(), a.clone())).collect();
    rename::run_pairs(&back).unwrap();
    assert!(names(&root).contains(&nfd), "NFD повернуто байт-у-байт");
    assert_eq!(fs::read_to_string(dotdir.join("в*середині.txt")).unwrap(), "inner");
    assert_eq!(fs::read_to_string(root.join("con.txt")).unwrap(), "con");
    let _ = fs::remove_dir_all(&base);
}

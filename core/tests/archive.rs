//! T16: archives. Every archive here is made by the test itself in a temporary folder.
use rlcore::archive::{self, CompressOpts, ExtractOpts, NEED_PASSWORD, WRONG_PASSWORD};
use rlcore::ops::{self, Job};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

fn tmp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("rl-arc-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    d
}

/// Every file under `root` → its bytes (relative paths), to prove nothing changed.
fn snapshot(root: &Path) -> BTreeMap<String, Vec<u8>> {
    let mut m = BTreeMap::new();
    fn walk(root: &Path, d: &Path, m: &mut BTreeMap<String, Vec<u8>>) {
        for e in fs::read_dir(d).unwrap().flatten() {
            let p = e.path();
            let rel = p.strip_prefix(root).unwrap().to_string_lossy().into_owned();
            if p.is_dir() {
                m.insert(format!("{rel}/"), vec![]);
                walk(root, &p, m);
            } else {
                m.insert(rel, fs::read(&p).unwrap());
            }
        }
    }
    walk(root, root, &mut m);
    m
}

fn names(dir: &Path) -> Vec<String> {
    let mut v: Vec<String> = fs::read_dir(dir).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
    v.sort();
    v
}

fn sh(cmd: &str, args: &[&str], cwd: &Path) {
    let st = Command::new(cmd).args(args).current_dir(cwd).env("COPYFILE_DISABLE", "1").output().unwrap();
    assert!(st.status.success(), "{cmd} {args:?}: {}", String::from_utf8_lossy(&st.stderr));
}

fn seven() -> String {
    rlcore::convert::tool("7zz").expect("7zz").to_string_lossy().into_owned()
}

fn extract(o: ExtractOpts) -> Result<Vec<String>, String> {
    let job = Job::default();
    archive::extract(&job, &o)?;
    Ok(job.status().pairs.into_iter().map(|p| p.1).collect())
}

fn compress(paths: &[&Path], format: &str, name: &str) -> Result<PathBuf, String> {
    let job = Job::default();
    archive::compress(&job, &CompressOpts { paths: paths.iter().map(|p| p.to_string_lossy().into_owned()).collect(), format: format.into(), name: name.into(), password: None })?;
    Ok(PathBuf::from(&job.status().pairs[0].1))
}

fn crc32(d: &[u8]) -> u32 {
    let mut c = !0u32;
    for &b in d {
        c ^= b as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 { (c >> 1) ^ 0xEDB8_8320 } else { c >> 1 };
        }
    }
    !c
}

/// A stored zip with raw name bytes and no UTF-8 flag — like old Windows Explorer makes.
fn windows_zip(path: &Path, entries: &[(Vec<u8>, &[u8])]) {
    let (mut out, mut cd) = (Vec::new(), Vec::new());
    for (name, data) in entries {
        let off = out.len() as u32;
        let crc = crc32(data);
        let hdr = |sig: u32, central: bool| {
            let mut h = Vec::new();
            h.extend(sig.to_le_bytes());
            if central {
                h.extend(20u16.to_le_bytes());
            }
            h.extend(20u16.to_le_bytes()); // version needed
            h.extend(0u16.to_le_bytes()); // flags: no UTF-8
            h.extend(0u16.to_le_bytes()); // stored
            h.extend(0x6000u16.to_le_bytes()); // 12:00
            h.extend(0x5a84u16.to_le_bytes()); // 2025-04-04
            h.extend(crc.to_le_bytes());
            h.extend((data.len() as u32).to_le_bytes());
            h.extend((data.len() as u32).to_le_bytes());
            h.extend((name.len() as u16).to_le_bytes());
            h.extend(0u16.to_le_bytes());
            if central {
                h.extend(0u16.to_le_bytes()); // comment
                h.extend(0u16.to_le_bytes()); // disk
                h.extend(0u16.to_le_bytes()); // internal attrs
                h.extend(if name.ends_with(b"/") { 0x10u32 } else { 0u32 }.to_le_bytes());
                h.extend(off.to_le_bytes());
            }
            h.extend(name);
            h
        };
        out.extend(hdr(0x0403_4b50, false));
        out.extend(*data);
        cd.extend(hdr(0x0201_4b50, true));
    }
    let cd_off = out.len() as u32;
    out.extend(&cd);
    out.extend(0x0605_4b50u32.to_le_bytes());
    out.extend([0u8; 4]);
    out.extend((entries.len() as u16).to_le_bytes());
    out.extend((entries.len() as u16).to_le_bytes());
    out.extend((cd.len() as u32).to_le_bytes());
    out.extend(cd_off.to_le_bytes());
    out.extend([0u8; 2]);
    fs::write(path, out).unwrap();
}

fn enc(s: &str, cp: &str) -> Vec<u8> {
    let mut c = Command::new("iconv").args(["-f", "UTF-8", "-t", cp]).stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).spawn().unwrap();
    use std::io::Write;
    c.stdin.take().unwrap().write_all(s.as_bytes()).unwrap();
    c.wait_with_output().unwrap().stdout
}

#[test]
fn names_kinds_and_volumes() {
    for (n, ok) in [("a.zip", true), ("a.tar.gz", true), ("a.TGZ", true), ("a.7z.001", true), ("a.part2.rar", true), ("a.z01", true), ("a.txt", false), ("a.docx", false)] {
        assert_eq!(archive::is_archive(Path::new(n)), ok, "{n}");
    }
    assert_eq!(archive::archive_stem(Path::new("/x/Звіт.tar.gz")), "Звіт");
    assert_eq!(archive::archive_stem(Path::new("/x/Кадри.7z.001")), "Кадри");
    assert_eq!(archive::archive_stem(Path::new("/x/Кадри.part01.rar")), "Кадри");
    assert_eq!(archive::archive_stem(Path::new("/x/Тека.zip")), "Тека");
    let d = tmp("vols");
    for n in ["x.part01.rar", "x.part02.rar", "x.part03.rar", "y.zip", "y.z01", "y.z02"] {
        fs::write(d.join(n), b"v").unwrap();
    }
    assert_eq!(archive::first_volume(&d.join("x.part03.rar")), d.join("x.part01.rar"));
    assert_eq!(archive::first_volume(&d.join("y.z02")), d.join("y.zip"));
    assert_eq!(archive::missing_volume(&d.join("x.part01.rar")), None);
    fs::remove_file(d.join("x.part02.rar")).unwrap();
    assert_eq!(archive::missing_volume(&d.join("x.part01.rar")).as_deref(), Some("x.part02.rar"));
    fs::remove_file(d.join("y.z01")).unwrap();
    assert_eq!(archive::missing_volume(&d.join("y.zip")).as_deref(), Some("y.z01"));
    assert!(archive::default_name(&[d.join("a"), d.join("b")]).starts_with("Архів 20"));
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn zip_with_cyrillic_round_trip() {
    let d = tmp("zip");
    let src = d.join("Проєкт Київ");
    fs::create_dir_all(src.join("Фото кадри/__MACOSX")).unwrap();
    fs::write(src.join("Звіт за квітень.txt"), "привіт, світе".repeat(50)).unwrap();
    fs::write(src.join("Фото кадри/кадр 1.jpg"), vec![7u8; 30_000]).unwrap();
    fs::write(src.join(".DS_Store"), b"junk").unwrap();
    fs::write(src.join("._Звіт за квітень.txt"), b"junk").unwrap();
    fs::write(src.join("Фото кадри/__MACOSX/x"), b"junk").unwrap();
    let before = snapshot(&d);
    let zip = compress(&[&src], "zip", "").unwrap();
    assert_eq!(zip.file_name().unwrap().to_string_lossy(), "Проєкт Київ.zip");
    let z = archive::read_zip(&zip).unwrap();
    let inside: Vec<String> = z.iter().map(|i| String::from_utf8_lossy(&i.raw).into_owned()).collect();
    assert!(inside.iter().all(|n| !n.contains(".DS_Store") && !n.contains("/._") && !n.contains("__MACOSX")), "{inside:?}");
    assert!(z.iter().filter(|i| i.raw.iter().any(|&b| b >= 128)).all(|i| i.utf8), "UTF-8 flag on Cyrillic names");
    // Looking inside, like a folder.
    let top = archive::dir(&zip, None, false).unwrap();
    assert_eq!(top.entries.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), vec!["Проєкт Київ"]);
    let inner = archive::dir(&zip.join("Проєкт Київ"), None, false).unwrap();
    let mut n: Vec<&str> = inner.entries.iter().map(|e| e.name.as_str()).collect();
    n.sort();
    assert_eq!(n, vec!["Звіт за квітень.txt", "Фото кадри"]);
    let report = inner.entries.iter().find(|e| e.name.starts_with("Звіт")).unwrap();
    assert_eq!(report.size, "привіт, світе".len() as u64 * 50);
    assert_eq!(report.path, format!("{}/Проєкт Київ/Звіт за квітень.txt", zip.display()));
    assert!(archive::dir(&zip.join("нема"), None, false).is_err());
    // A second archive of the same thing: (2), nothing overwritten.
    let zip2 = compress(&[&src], "zip", "").unwrap();
    assert_eq!(zip2.file_name().unwrap().to_string_lossy(), "Проєкт Київ (2).zip");
    // Extract: one folder inside → it becomes the result (taken name → "(2)"), byte for byte, no clutter.
    let made = extract(ExtractOpts { archive: zip.to_string_lossy().into(), ..Default::default() }).unwrap();
    assert_eq!(made, vec![d.join("Проєкт Київ (2)").to_string_lossy().into_owned()]);
    let a = snapshot(&src);
    let b = snapshot(&d.join("Проєкт Київ (2)"));
    let clean: BTreeMap<_, _> = a.into_iter().filter(|(k, _)| !archive::is_junk(k.trim_end_matches('/'))).collect();
    assert_eq!(clean, b);
    // Originals unchanged; no temporary leftovers.
    let mut after = snapshot(&d);
    after.retain(|k, _| before.contains_key(k));
    assert_eq!(after, before);
    assert!(names(&d).iter().all(|n| !n.starts_with(".rlarc-")), "{:?}", names(&d));
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn several_files_go_into_a_folder_of_their_own() {
    let d = tmp("multi");
    for n in ["а.txt", "б.txt"] {
        fs::write(d.join(n), n).unwrap();
    }
    let zip = compress(&[&d.join("а.txt"), &d.join("б.txt")], "zip", "").unwrap();
    assert!(zip.file_name().unwrap().to_string_lossy().starts_with("Архів 20"));
    let named = compress(&[&d.join("а.txt"), &d.join("б.txt")], "zip", "Літери.zip").unwrap();
    assert_eq!(named.file_name().unwrap().to_string_lossy(), "Літери.zip");
    let made = extract(ExtractOpts { archive: named.to_string_lossy().into(), ..Default::default() }).unwrap();
    assert_eq!(made, vec![d.join("Літери").to_string_lossy().into_owned()]);
    assert_eq!(names(&d.join("Літери")), vec!["а.txt", "б.txt"]);
    // One plain file inside (x.txt.gz) → the file itself next to it, under a free name.
    sh("gzip", &["-k", "а.txt"], &d);
    let made = extract(ExtractOpts { archive: d.join("а.txt.gz").to_string_lossy().into(), ..Default::default() }).unwrap();
    assert_eq!(made, vec![d.join("а (2).txt").to_string_lossy().into_owned()]);
    assert_eq!(fs::read_to_string(d.join("а (2).txt")).unwrap(), "а.txt");
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn windows_zips_in_cp866_cp1125_cp1251() {
    let d = tmp("win");
    let cases = [
        ("CP866", vec!["Документы/", "Документы/Отчет за апрель.txt", "фото_Москва.jpg"]),
        ("CP1251", vec!["Документи/", "Документи/Звіт за квітень.txt", "фото_Київ.jpg"]),
        ("CP1125", vec!["Звіти/", "Звіти/Ґанок і їжак.txt", "Підсумок.txt"]),
    ];
    for (cp, list) in &cases {
        let zip = d.join(format!("win_{cp}.zip"));
        let entries: Vec<(Vec<u8>, &[u8])> = list.iter().map(|n| (enc(n, cp), if n.ends_with('/') { &b""[..] } else { &b"hello"[..] })).collect();
        windows_zip(&zip, &entries);
        let raw: Vec<Vec<u8>> = list.iter().map(|n| enc(n, cp)).collect();
        let refs: Vec<&[u8]> = raw.iter().map(|v| v.as_slice()).collect();
        assert_eq!(archive::pick_charset(&refs), cp.to_lowercase(), "{cp}");
        let top = archive::dir(&zip, None, false).unwrap();
        let mut shown: Vec<&str> = top.entries.iter().map(|e| e.name.as_str()).collect();
        shown.sort();
        let mut want: Vec<&str> = list.iter().filter(|n| !n[..n.len() - 1].contains('/')).map(|n| n.trim_end_matches('/')).collect();
        want.sort();
        assert_eq!(shown, want, "{cp}");
        let made = extract(ExtractOpts { archive: zip.to_string_lossy().into(), ..Default::default() }).unwrap();
        let out = PathBuf::from(&made[0]);
        assert_eq!(out.file_name().unwrap().to_string_lossy(), format!("win_{cp}"));
        for n in list.iter().filter(|n| !n.ends_with('/')) {
            assert_eq!(fs::read(out.join(n)).unwrap(), b"hello", "{cp}: {n} → {:?}", snapshot(&out).keys());
        }
        // Taking out one file from inside a folder: the right name, straight into the destination.
        let dest = d.join(format!("one_{cp}"));
        fs::create_dir(&dest).unwrap();
        let inner = list[1].to_string();
        extract(ExtractOpts { archive: zip.to_string_lossy().into(), items: vec![inner.clone()], dest: dest.to_string_lossy().into(), password: None }).unwrap();
        assert_eq!(names(&dest), vec![inner.rsplit('/').next().unwrap().to_string()]);
        // Quick Look copy in a temporary folder.
        let p = archive::peek(&zip, &inner, None).unwrap();
        assert_eq!(fs::read(&p).unwrap(), b"hello");
        assert!(p.ends_with(&inner));
    }
    // A macOS `zip` without the UTF-8 flag (valid UTF-8 bytes) stays UTF-8.
    let mac = d.join("mac.zip");
    windows_zip(&mac, &[("Тека/".as_bytes().to_vec(), b""), ("Тека/файл.txt".as_bytes().to_vec(), b"hello")]);
    let made = extract(ExtractOpts { archive: mac.to_string_lossy().into(), ..Default::default() }).unwrap();
    assert_eq!(fs::read(PathBuf::from(&made[0]).join("файл.txt")).unwrap(), b"hello");
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn password_7z_and_zip_never_in_arguments() {
    let d = tmp("pw");
    let src = d.join("Секрет");
    fs::create_dir(&src).unwrap();
    // Incompressible data, so extraction takes a moment and `ps` can look at it.
    let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
    let data: Vec<u8> = (0..24_000_000)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect();
    fs::write(src.join("дані.bin"), &data).unwrap();
    fs::write(src.join("нотатка.txt"), "таємно").unwrap();
    let pw = "Sekret-4821";
    sh(&seven(), &["a", "-t7z", &format!("-p{pw}"), "-mhe=on", "-mx=1", "s.7z", "Секрет"], &d);
    sh(&seven(), &["a", "-tzip", &format!("-p{pw}"), "-mx=1", "s.zip", "Секрет/нотатка.txt"], &d);
    let a7 = d.join("s.7z");
    assert_eq!(archive::dir(&a7, None, false).unwrap_err(), NEED_PASSWORD);
    assert_eq!(archive::dir(&a7, Some("невірний"), false).unwrap_err(), WRONG_PASSWORD);
    let top = archive::dir(&a7, Some(pw), false).unwrap();
    assert_eq!(top.entries[0].name, "Секрет");
    // Zip headers are open; extraction needs the password.
    assert_eq!(archive::dir(&d.join("s.zip"), None, false).unwrap().entries[0].name, "Секрет");
    let e = extract(ExtractOpts { archive: d.join("s.zip").to_string_lossy().into(), ..Default::default() }).unwrap_err();
    assert_eq!(e, NEED_PASSWORD);
    let e = extract(ExtractOpts { archive: d.join("s.zip").to_string_lossy().into(), password: Some("ні".into()), ..Default::default() }).unwrap_err();
    assert_eq!(e, WRONG_PASSWORD);
    assert!(names(&d).iter().all(|n| !n.starts_with(".rlarc-")), "failed runs clean up");
    // Right password: extraction as a job, while `ps` watches every process's arguments.
    let out = d.join("out");
    fs::create_dir(&out).unwrap();
    let id = archive::start_extract(ExtractOpts { archive: a7.to_string_lossy().into(), dest: out.to_string_lossy().into(), password: Some(pw.into()), ..Default::default() }).unwrap();
    let (mut seen_7zz, mut leaked) = (false, false);
    let until = Instant::now() + Duration::from_secs(60);
    loop {
        let ps = Command::new("/bin/ps").args(["-axww", "-o", "args="]).output().unwrap();
        let s = String::from_utf8_lossy(&ps.stdout);
        seen_7zz |= s.lines().any(|l| l.contains("7zz") && l.contains("s.7z"));
        if let Some(l) = s.lines().find(|l| l.contains("7zz") && (l.contains(pw) || l.contains("ekret-48"))) {
            eprintln!("leak: {l}");
            leaked = true;
        }
        let st = ops::get_job(id).unwrap().status();
        if st.state != "running" && st.state != "scanning" {
            assert_eq!(st.state, "done", "{:?}", st.error);
            break;
        }
        assert!(Instant::now() < until);
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(!leaked, "the password showed up in a process's arguments");
    let args = archive::last_args();
    assert!(args.iter().any(|a| a.iter().any(|x| x.ends_with("s.7z"))), "{args:?}");
    // A bare `-p` (compress with a password asks on stdin) is fine; `-p<secret>` never.
    assert!(args.iter().flatten().all(|x| !x.contains(pw) && !(x.starts_with("-p") && x.len() > 2)), "{args:?}");
    eprintln!("7zz seen in ps while extracting: {seen_7zz}");
    assert_eq!(fs::read(out.join("Секрет/дані.bin")).unwrap(), data);
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn split_7z_from_any_volume_and_a_missing_one() {
    let d = tmp("split");
    let src = d.join("Кадри");
    fs::create_dir(&src).unwrap();
    let data: Vec<u8> = (0..400_000u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
    fs::write(src.join("кліп.bin"), &data).unwrap();
    sh(&seven(), &["a", "-mx=0", "-v100k", "Кадри.7z", "Кадри"], &d);
    assert!(d.join("Кадри.7z.004").exists());
    // Opened from the third volume: the first one is used, the rest picked up.
    let listing = archive::dir(&d.join("Кадри.7z.003"), None, false).unwrap();
    assert_eq!(listing.entries[0].name, "Кадри");
    let out = d.join("out");
    fs::create_dir(&out).unwrap();
    let made = extract(ExtractOpts { archive: d.join("Кадри.7z.003").to_string_lossy().into(), dest: out.to_string_lossy().into(), ..Default::default() }).unwrap();
    assert_eq!(made, vec![out.join("Кадри").to_string_lossy().into_owned()]);
    assert_eq!(fs::read(out.join("Кадри/кліп.bin")).unwrap(), data);
    fs::rename(d.join("Кадри.7z.002"), d.join("відкладено")).unwrap();
    let e = archive::start_extract(ExtractOpts { archive: d.join("Кадри.7z.001").to_string_lossy().into(), ..Default::default() }).unwrap_err();
    assert_eq!(e, "Бракує тому Кадри.7z.002");
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn tar_gz_list_extract_and_pick() {
    let d = tmp("tgz");
    fs::create_dir_all(d.join("Сайт/css")).unwrap();
    fs::write(d.join("Сайт/index.html"), "<h1>Привіт</h1>").unwrap();
    fs::write(d.join("Сайт/css/стиль.css"), "body{}").unwrap();
    fs::write(d.join("readme.txt"), "читай").unwrap();
    sh("/usr/bin/tar", &["-czf", "архів сайту.tar.gz", "Сайт", "readme.txt"], &d);
    let before = snapshot(&d);
    let a = d.join("архів сайту.tar.gz");
    let top = archive::dir(&a, None, false).unwrap();
    let mut n: Vec<&str> = top.entries.iter().map(|e| e.name.as_str()).collect();
    n.sort();
    assert_eq!(n, vec!["readme.txt", "Сайт"]);
    let css = archive::dir(&a.join("Сайт/css"), None, false).unwrap();
    assert_eq!(css.entries[0].name, "стиль.css");
    assert_eq!(css.entries[0].size, 6);
    assert!(css.entries[0].mtime > 1_700_000_000);
    // Two things inside → a folder named after the archive.
    let made = extract(ExtractOpts { archive: a.to_string_lossy().into(), ..Default::default() }).unwrap();
    assert_eq!(made, vec![d.join("архів сайту").to_string_lossy().into_owned()]);
    assert_eq!(fs::read_to_string(d.join("архів сайту/Сайт/css/стиль.css")).unwrap(), "body{}");
    // Only the chosen folder, into another place.
    let dest = d.join("інша");
    fs::create_dir(&dest).unwrap();
    extract(ExtractOpts { archive: a.to_string_lossy().into(), items: vec!["Сайт/css".into()], dest: dest.to_string_lossy().into(), password: None }).unwrap();
    assert_eq!(names(&dest), vec!["css"]);
    assert_eq!(names(&dest.join("css")), vec!["стиль.css"]);
    let mut after = snapshot(&d);
    after.retain(|k, _| before.contains_key(k));
    assert_eq!(after, before);
    let _ = fs::remove_dir_all(&d);
}

#[test]
fn seven_z_format_and_cancel_cleans_up() {
    let d = tmp("cancel");
    let src = d.join("Велике");
    fs::create_dir(&src).unwrap();
    let mut x: u64 = 88172645463325252;
    let big: Vec<u8> = (0..80_000_000)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect();
    fs::write(src.join("дані.bin"), &big).unwrap();
    let id = archive::start_compress(CompressOpts { paths: vec![src.to_string_lossy().into()], format: "7z".into(), name: String::new(), password: None }).unwrap();
    std::thread::sleep(Duration::from_millis(150));
    ops::cancel_job(id);
    let until = Instant::now() + Duration::from_secs(30);
    let st = loop {
        let st = ops::get_job(id).unwrap().status();
        if st.state != "running" && st.state != "scanning" {
            break st;
        }
        assert!(Instant::now() < until);
        std::thread::sleep(Duration::from_millis(20));
    };
    assert_eq!(st.state, "cancelled");
    assert_eq!(names(&d), vec!["Велике"], "no archive, no temporary file");
    // A small 7z goes through.
    fs::write(src.join("дані.bin"), b"small").unwrap();
    let a = compress(&[&src], "7z", "").unwrap();
    assert_eq!(a.file_name().unwrap().to_string_lossy(), "Велике.7z");
    assert_eq!(archive::dir(&a.join("Велике"), None, false).unwrap().entries[0].name, "дані.bin");
    let _ = fs::remove_dir_all(&d);
}

/// Compress with a password (7z, names hidden): without it the list and the extraction ask for it, with it the
/// files come back byte for byte. A Ukrainian password works in 7z; zip refuses non-ASCII.
#[test]
fn compress_with_password_roundtrip() {
    let d = tmp("pw-compress");
    let src = d.join("Секрет");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("лист.txt"), "привіт").unwrap();
    let job = Job::default();
    archive::compress(&job, &CompressOpts { paths: vec![src.to_string_lossy().into()], format: "7z".into(), name: String::new(), password: Some("пароль-123".into()) }).unwrap();
    let arc = PathBuf::from(&job.status().pairs[0].1);
    assert_eq!(archive::dir(&arc, None, false).unwrap_err(), NEED_PASSWORD, "names must be hidden");
    assert_eq!(archive::dir(&arc, Some("не той"), false).unwrap_err(), WRONG_PASSWORD);
    let out = d.join("назад");
    fs::create_dir_all(&out).unwrap();
    extract(ExtractOpts { archive: arc.to_string_lossy().into(), items: vec![], dest: out.to_string_lossy().into(), password: Some("пароль-123".into()) }).unwrap();
    assert_eq!(fs::read_to_string(out.join("Секрет").join("лист.txt")).unwrap(), "привіт");
    let z = archive::compress(&Job::default(), &CompressOpts { paths: vec![src.to_string_lossy().into()], format: "zip".into(), name: "z".into(), password: Some("пароль".into()) });
    assert!(z.unwrap_err().contains("латиницею"));
    fs::remove_dir_all(&d).ok();
}

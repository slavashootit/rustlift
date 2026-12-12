//! T25: conversion by task. Every test makes its own files in a throwaway folder (ffmpeg -f lavfi, magick, say),
//! converts them and checks the result — and that the original is byte for byte the same.

use rlcore::convert::{self, Opts};
use rlcore::ops::{self, JobStatus};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

fn lab(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("rl-convert25-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    d
}

fn sh(prog: &str, args: &[&str]) {
    let t = convert::tool(prog).unwrap_or_else(|| panic!("немає {prog}"));
    let o = Command::new(t).args(args).output().unwrap();
    assert!(o.status.success(), "{prog} {args:?}: {}", String::from_utf8_lossy(&o.stderr));
}

fn out(prog: &str, args: &[&str]) -> String {
    let o = Command::new(convert::tool(prog).unwrap()).args(args).output().unwrap();
    String::from_utf8_lossy(&o.stdout).into_owned() + &String::from_utf8_lossy(&o.stderr)
}

fn wait(id: u64) -> JobStatus {
    let t = Instant::now();
    loop {
        let s = ops::get_job(id).unwrap().status();
        if matches!(s.state, "done" | "failed" | "cancelled") {
            return s;
        }
        assert!(t.elapsed() < Duration::from_secs(300), "завдання зависло");
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn convert(paths: &[&Path], o: Opts) -> JobStatus {
    let id = convert::start(paths.iter().map(|p| p.to_path_buf()).collect(), o).unwrap();
    wait(id)
}

fn leftovers(d: &Path) -> Vec<String> {
    fs::read_dir(d).unwrap().filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.starts_with(".rlconv-")).collect()
}

fn ffprobe(f: &Path, entries: &str) -> String {
    out("ffprobe", &["-v", "error", "-select_streams", "v:0", "-show_entries", entries, "-of", "default=nw=1", f.to_str().unwrap()])
}

fn duration(f: &Path) -> f64 {
    out("ffprobe", &["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", f.to_str().unwrap()]).trim().parse().unwrap()
}

/// Converts one file and checks: result exists, original unchanged, no temporary files left.
fn check_one(src: &Path, o: Opts) -> PathBuf {
    let before = fs::read(src).unwrap();
    let s = convert(&[src], o);
    assert_eq!(s.state, "done", "{}: {:?}", src.display(), s.error);
    let dest = PathBuf::from(&s.pairs[0].1);
    assert!(dest.exists(), "{}", dest.display());
    assert_eq!(fs::read(src).unwrap(), before, "оригінал змінився: {}", src.display());
    assert!(leftovers(src.parent().unwrap()).is_empty(), "лишилися тимчасові: {:?}", leftovers(src.parent().unwrap()));
    dest
}

fn o(target: &str) -> Opts {
    Opts { target: target.into(), ..Default::default() }
}

/// A test video: pattern (`size`), 25 fps, with a tone; noise makes it hard to compress.
fn test_video(d: &Path, name: &str, secs: u32, size: &str, noisy: bool) -> PathBuf {
    let f = d.join(name);
    let dur = secs.to_string();
    let src = format!("testsrc2=size={size}:rate=25:duration={dur}");
    let tone = format!("sine=frequency=440:duration={dur}");
    let mut a = vec!["-v", "error", "-y", "-f", "lavfi", "-i", &src, "-f", "lavfi", "-i", &tone];
    if noisy {
        a.extend(["-vf", "noise=alls=40:allf=t"]);
    }
    a.extend(["-c:v", "libx264", "-preset", "ultrafast", "-crf", "16", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest"]);
    a.push(f.to_str().unwrap());
    sh("ffmpeg", &a);
    f
}

/// Mean luma of the first frame (8-bit scale).
fn yavg(f: &Path) -> f64 {
    let t = out("ffmpeg", &["-v", "error", "-i", f.to_str().unwrap(), "-vf", "scale=640:-2,format=yuv420p,signalstats,metadata=print:file=-", "-frames:v", "1", "-f", "null", "-"]);
    t.lines().find_map(|l| l.split("YAVG=").nth(1)).and_then(|v| v.trim().parse().ok()).expect("YAVG")
}

/// A PDF with one big picture page and a text page with "Rustlift".
fn photo_pdf(d: &Path, name: &str) -> PathBuf {
    let f = d.join(name);
    let pic = d.join("big.png");
    sh("magick", &["-size", "2400x1800", "plasma:", pic.to_str().unwrap()]);
    let photo = d.join("photo.pdf");
    sh("magick", &["-units", "PixelsPerInch", pic.to_str().unwrap(), "-set", "density", "300", "-quality", "98", photo.to_str().unwrap()]);
    let text = d.join("text.pdf");
    sh("magick", &["-size", "595x842", "xc:white", text.to_str().unwrap()]);
    // a real text page (selectable text) through the system's cupsfilter; a blank page when it is not there
    let txt = d.join("t.txt");
    fs::write(&txt, "Rustlift proba\n").unwrap();
    let real = d.join("real.pdf");
    let _ = Command::new("/usr/sbin/cupsfilter").arg(&txt).stdout(fs::File::create(&real).unwrap()).stderr(std::process::Stdio::null()).status();
    let mut parts = vec![photo.to_str().unwrap().to_string()];
    if fs::metadata(&real).is_ok_and(|m| m.len() > 0) {
        parts.push(real.to_str().unwrap().to_string());
    } else {
        parts.push(text.to_str().unwrap().to_string());
    }
    let mut a: Vec<&str> = vec!["--empty", "--pages"];
    a.extend(parts.iter().map(|s| s.as_str()));
    a.extend(["--", f.to_str().unwrap()]);
    sh("qpdf", &a);
    for t in [&pic, &photo, &text, &txt, &real] {
        let _ = fs::remove_file(t);
    }
    f
}

/// Page sizes in pt from pdfinfo.
fn page_sizes(f: &Path, n: u32) -> Vec<(f64, f64)> {
    let t = out("pdfinfo", &["-f", "1", "-l", &n.to_string(), f.to_str().unwrap()]);
    t.lines()
        .filter(|l| l.starts_with("Page") && l.contains("size:"))
        .filter_map(|l| {
            let v: Vec<f64> = l.split("size:").nth(1)?.split_whitespace().filter_map(|x| x.parse().ok()).collect();
            Some((v[0], v[1]))
        })
        .collect()
}

fn near(a: (f64, f64), b: (f64, f64)) -> bool {
    (a.0 - b.0).abs() < 1.5 && (a.1 - b.1).abs() < 1.5
}

fn pages(f: &Path) -> u32 {
    convert::pdf_page_count(f).unwrap()
}

#[test]
fn hdr_lightens_to_real_sdr() {
    let d = lab("hdr");
    let hlg = d.join("phone.mov");
    sh("ffmpeg", &["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=1920x1080:d=2:r=30", "-vf", "format=yuv420p10le", "-c:v", "libx265",
        "-x265-params", "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc", "-tag:v", "hvc1", hlg.to_str().unwrap()]);
    assert!(convert::probe(&hlg).unwrap().hdr, "HLG розпізнано");
    let r = check_one(&hlg, Opts { height: 720, ..o("light") });
    assert_eq!(r.file_name().unwrap().to_string_lossy(), "phone (720p).mp4");
    let info = ffprobe(&r, "stream=height,pix_fmt,color_transfer");
    assert!(info.contains("height=720") && info.contains("pix_fmt=yuv420p") && info.contains("color_transfer=bt709"), "{info}");
    // A plain 8-bit encode keeps HLG code values (washed out); a real conversion changes them.
    let naive = d.join("naive.mp4");
    sh("ffmpeg", &["-v", "error", "-y", "-i", hlg.to_str().unwrap(), "-vf", "scale=1280:720", "-c:v", "libx264", "-pix_fmt", "yuv420p", naive.to_str().unwrap()]);
    let (a, b) = (yavg(&naive), yavg(&r));
    assert!((a - b).abs() > 3.0, "HDR не перетворено: наївно {a}, у нас {b}");
}

#[test]
fn sdr_light_takes_the_fast_path() {
    let d = lab("sdr");
    let v = test_video(&d, "clip.mp4", 2, "1920x1080", false);
    assert!(!convert::probe(&v).unwrap().hdr);
    let r = check_one(&v, o("light"));
    assert_eq!(r.file_name().unwrap().to_string_lossy(), "clip (1080p).mp4");
    assert!(ffprobe(&r, "stream=height").contains("height=1080"));
    assert!((yavg(&v) - yavg(&r)).abs() < 3.0, "SDR не мав змінити яскравість");
    let small = test_video(&d, "small.mp4", 1, "640x360", false);
    assert!(ffprobe(&check_one(&small, Opts { height: 720, ..o("light") }), "stream=height").contains("height=360"), "без збільшення");
}

#[test]
fn fit_two_pass_into_one_megabyte() {
    let d = lab("fit");
    let v = test_video(&d, "noisy.mp4", 10, "1280x720", true);
    assert!(fs::metadata(&v).unwrap().len() > 2_000_000, "джерело має бути більшим за ціль");
    let r = check_one(&v, Opts { mb: 1, ..o("shrink") });
    let n = fs::metadata(&r).unwrap().len();
    assert!(n <= 1_000_000, "{n} байтів");
    assert!(n >= 850_000, "двопрохідне має влучати близько до цілі: {n}");
    let names: Vec<String> = fs::read_dir(&d).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
    assert!(names.iter().all(|n| !n.contains(".log") && !n.contains("ffmpeg2pass")), "статистика лишилась: {names:?}");
}

#[test]
fn trim_from_to() {
    let d = lab("trim");
    let v = test_video(&d, "long.mp4", 8, "1280x720", true);
    let r = check_one(&v, Opts { mb: 1, from: 2.0, to: 5.0, ..o("shrink") });
    let t = duration(&r);
    assert!((t - 3.0).abs() <= 0.15, "тривалість {t}");
    assert_eq!(convert::parse_clock("1:20"), Some(80.0));
    assert_eq!(convert::parse_clock("1:02:03"), Some(3723.0));
    assert_eq!(convert::parse_clock(""), Some(0.0));
    assert_eq!(convert::parse_clock("абв"), None);
    let s = convert(&[&v], Opts { mb: 1, from: 5.0, to: 2.0, ..o("shrink") });
    assert_eq!(s.state, "failed");
    assert!(s.error.unwrap_or_default().contains("пізніше"));
}

#[test]
fn cancel_in_two_pass_cleans_up() {
    let d = lab("cancel");
    let v = test_video(&d, "long.mp4", 40, "1920x1080", true);
    let before = fs::read(&v).unwrap();
    let id = convert::start(vec![v.clone()], Opts { mb: 5, ..o("shrink") }).unwrap();
    let t = Instant::now();
    loop {
        let s = ops::get_job(id).unwrap().status();
        if s.current.first().is_some_and(|c| c.frac > 0.55) {
            break; // second pass
        }
        assert!(t.elapsed() < Duration::from_secs(180), "другий прохід не почався");
        std::thread::sleep(Duration::from_millis(30));
    }
    ops::cancel_job(id);
    let s = wait(id);
    assert_eq!(s.state, "cancelled");
    assert!(leftovers(&d).is_empty(), "{:?}", leftovers(&d));
    assert_eq!(fs::read(&v).unwrap(), before);
}

#[test]
fn sound_as_is_and_voice_notes() {
    let d = lab("sound");
    let v = test_video(&d, "clip.mp4", 2, "640x360", false);
    let m = check_one(&v, o("audio_copy"));
    assert_eq!(m.file_name().unwrap().to_string_lossy(), "clip.m4a");
    let a = out("ffprobe", &["-v", "error", "-select_streams", "a:0", "-show_entries", "stream=codec_name,bit_rate", "-of", "csv=p=0", m.to_str().unwrap()]);
    let b = out("ffprobe", &["-v", "error", "-select_streams", "a:0", "-show_entries", "stream=codec_name,bit_rate", "-of", "csv=p=0", v.to_str().unwrap()]);
    assert_eq!(a.split(',').next(), Some("aac"));
    assert_eq!(a, b, "без перекодування");
    let ogg = d.join("voice.ogg");
    sh("ffmpeg", &["-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=300:duration=2", "-c:a", "libopus", ogg.to_str().unwrap()]);
    let mp3 = check_one(&ogg, o("mp3"));
    assert!(out("ffprobe", &["-v", "error", "-show_entries", "stream=codec_name", "-of", "csv=p=0", mp3.to_str().unwrap()]).contains("mp3"));
    assert_eq!(convert::copy_ext("pcm_s24le"), "wav");
    // Sony XAVC: big-endian LPCM → little-endian WAV, losslessly
    let sony = d.join("C0001.mov");
    sh("ffmpeg", &["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=320x240:d=1:r=25", "-f", "lavfi", "-i", "sine=duration=1", "-shortest", "-c:v", "libx264", "-c:a", "pcm_s16be", sony.to_str().unwrap()]);
    let w = check_one(&sony, o("audio_copy"));
    assert_eq!(w.file_name().unwrap().to_string_lossy(), "C0001.wav");
    assert!(out("ffprobe", &["-v", "error", "-show_entries", "stream=codec_name", "-of", "csv=p=0", w.to_str().unwrap()]).contains("pcm_s16le"));
    assert_eq!(convert::copy_ext("opus"), "opus");
}

#[test]
fn speech_to_text() {
    if convert::tool("parakeet-mlx").is_none() {
        eprintln!("SKIP parakeet-mlx нема");
        return;
    }
    let d = lab("text");
    let aiff = d.join("s.aiff");
    let ok = Command::new("/usr/bin/say").args(["-v", "Samantha", "-o", aiff.to_str().unwrap(), "The quick brown fox jumps over the lazy dog."]).status().unwrap();
    assert!(ok.success());
    let v = d.join("talk.mp4");
    sh("ffmpeg", &["-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=320x240:r=25", "-i", aiff.to_str().unwrap(), "-shortest", "-c:v", "libx264", "-c:a", "aac", v.to_str().unwrap()]);
    check_one(&v, o("text"));
    let txt = d.join("talk.txt");
    let t = fs::read_to_string(&txt).unwrap().to_lowercase();
    assert!(t.contains("fox"), "{t}");
    assert!(d.join("talk.srt").exists());
}

#[test]
fn join_pictures_and_pdfs_in_order() {
    let d = lab("join");
    sh("magick", &["-size", "400x300", "xc:red", d.join("b-перше.jpg").to_str().unwrap()]);
    sh("magick", &["-size", "300x600", "xc:green", d.join("a-друге.png").to_str().unwrap()]);
    let two = d.join("два.pdf");
    sh("magick", &["-size", "200x200", "xc:blue", "xc:yellow", two.to_str().unwrap()]);
    let srcs = [d.join("b-перше.jpg"), two.clone(), d.join("a-друге.png")];
    let refs: Vec<&Path> = srcs.iter().map(|p| p.as_path()).collect();
    let before: Vec<Vec<u8>> = srcs.iter().map(|s| fs::read(s).unwrap()).collect();
    let s = convert(&refs, Opts { name: "Для клієнта".into(), ..o("pdf") });
    assert_eq!(s.state, "done", "{:?}", s.error);
    let pdf = PathBuf::from(&s.pairs[0].1);
    assert_eq!(pdf, d.join("Для клієнта.pdf"));
    assert_eq!(pages(&pdf), 4);
    // order as given: red (landscape) first, then blue, yellow, then green (portrait)
    let sizes = page_sizes(&pdf, 4);
    assert!(near(sizes[0], (842.0, 631.5)), "{sizes:?}");
    assert!(near(sizes[1], (200.0, 200.0)), "PDF-сторінки як є: {sizes:?}");
    assert!(near(sizes[3], (421.0, 842.0)), "{sizes:?}");
    for (s, b) in srcs.iter().zip(&before) {
        assert_eq!(&fs::read(s).unwrap(), b);
    }
    // A4 with margins: every picture page is A4
    let a4 = convert(&[&srcs[0], &srcs[2]], Opts { page: "a4".into(), name: "a4".into(), ..o("pdf") });
    assert_eq!(a4.state, "done", "{:?}", a4.error);
    let a4s = page_sizes(&d.join("a4.pdf"), 2);
    assert!(near(a4s[0], (842.0, 595.0)), "альбомна A4 для альбомного фото: {a4s:?}");
    assert!(near(a4s[1], (595.0, 842.0)), "{a4s:?}");
    assert!(leftovers(&d).is_empty());
    // one PDF alone is not offered for joining; two are
    assert!(convert::targets(std::slice::from_ref(&two)).iter().all(|t| t.id != "pdf"));
}

#[test]
fn shrink_pdf_keeps_text() {
    let d = lab("pdfshrink");
    let f = photo_pdf(&d, "кошторис.pdf");
    let r = check_one(&f, Opts { pdf_level: "mail".into(), ..o("pdf_shrink") });
    assert_eq!(r.file_name().unwrap().to_string_lossy(), "кошторис (легше).pdf");
    assert!(fs::metadata(&r).unwrap().len() < fs::metadata(&f).unwrap().len() * 95 / 100);
    assert_eq!(pages(&r), 2);
    let text = out("pdftotext", &[r.to_str().unwrap(), "-"]);
    let src_text = out("pdftotext", &[f.to_str().unwrap(), "-"]);
    if src_text.contains("Rustlift") {
        assert!(text.contains("Rustlift"), "текст лишився текстом: {text}");
    }
    let strong = check_one(&f, Opts { pdf_level: "strong".into(), ..o("pdf_shrink") });
    assert!(fs::metadata(&strong).unwrap().len() <= fs::metadata(&r).unwrap().len());
    // already small → no new file
    let s = convert(&[&strong], Opts { pdf_level: "mail".into(), ..o("pdf_shrink") });
    assert_eq!(s.state, "failed");
    assert!(s.error.unwrap_or_default().contains("вже стиснутий"));
    assert!(!d.join("кошторис (легше) (легше).pdf").exists());
    assert!(leftovers(&d).is_empty());
}

#[test]
fn pdf_pages_keep_drop_rotate() {
    let d = lab("pages");
    let f = d.join("five.pdf");
    sh("magick", &["-size", "100x140", "xc:red", "xc:green", "xc:blue", "xc:white", "xc:black", f.to_str().unwrap()]);
    assert_eq!(convert::parse_pages("1-3, 7", 9).unwrap(), vec![1, 2, 3, 7]);
    assert_eq!(convert::pages_spec(&[1, 2, 3, 7]), "1-3,7");
    assert!(convert::parse_pages("2, 9", 5).unwrap_err().contains("лише 5"));
    let keep = check_one(&f, Opts { pages: "1, 3".into(), pages_mode: "keep".into(), ..o("pdf_pages") });
    assert_eq!(keep.file_name().unwrap().to_string_lossy(), "five (стор. 1,3).pdf");
    assert_eq!(pages(&keep), 2);
    let drop = check_one(&f, Opts { pages: "2".into(), pages_mode: "drop".into(), ..o("pdf_pages") });
    assert_eq!(pages(&drop), 4);
    let rot = check_one(&f, Opts { pages: "1".into(), pages_mode: "rotate".into(), ..o("pdf_pages") });
    let raw = out("qpdf", &["--qdf", "--object-streams=disable", rot.to_str().unwrap(), "-"]);
    assert!(raw.contains("/Rotate 90"), "поворот");
    let bad = convert(&[&f], Opts { pages: "9".into(), pages_mode: "keep".into(), ..o("pdf_pages") });
    assert_eq!(bad.state, "failed");
    assert!(bad.error.unwrap_or_default().contains("лише 5"));
    let all = convert(&[&f], Opts { pages: "1-5".into(), pages_mode: "drop".into(), ..o("pdf_pages") });
    assert_eq!(all.state, "failed");
}

#[test]
fn menu_by_task_and_old_targets_still_work() {
    let d = lab("menu");
    for n in ["a.mov", "b.pdf", "c.pdf", "d.ogg"] {
        fs::write(d.join(n), b"x").unwrap();
    }
    let ids = |names: &[&str]| -> Vec<String> {
        convert::targets(&names.iter().map(|n| d.join(n)).collect::<Vec<_>>()).into_iter().map(|t| t.id).collect()
    };
    let v = ids(&["a.mov"]);
    assert!(!v.contains(&"proxy".to_string()) && !v.contains(&"telegram".to_string()), "{v:?}");
    assert!(v.contains(&"light".to_string()) && v.contains(&"text".to_string()));
    assert!(ids(&["b.pdf", "c.pdf"]).contains(&"pdf".to_string()), "два PDF можна зібрати");
    assert_eq!(ids(&["d.ogg"]), ["mp3", "wav", "stem_voice", "stem_minus", "stem_drums", "denoise", "speed", "text"]);
    // old saved choices still run
    let v = test_video(&d, "old.mp4", 1, "640x360", false);
    let tg = check_one(&v, o("telegram"));
    assert_eq!(tg.file_name().unwrap().to_string_lossy(), "old (Telegram).mp4");
    assert!(convert::start(vec![v.clone()], o("proxy")).is_ok());
}

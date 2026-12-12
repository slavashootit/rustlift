//! T14: conversions. Every test makes its own pictures, videos and PDFs in a throwaway folder (sips, magick,
//! ffmpeg -f lavfi), converts them and checks the result — and that the original is byte for byte the same.
//! A real camera RAW can be added with RUSTLIFT_RAW_SAMPLE=/path/to/file (it is copied, never touched).

use rlcore::convert::{self, Opts};
use rlcore::ops::{self, JobStatus};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

fn lab(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("rl-convert-{name}-{}", std::process::id()));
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

fn p(d: &Path, n: &str) -> String {
    d.join(n).to_string_lossy().into_owned()
}

/// A 400×300 JPEG with a shooting date and "rotate 90" orientation: the source of the other pictures.
fn base_jpeg(d: &Path) -> PathBuf {
    let f = d.join("base.jpg");
    sh("magick", &["-size", "400x300", "gradient:red-blue", "-fill", "white", "-draw", "rectangle 0,0 100,50", f.to_str().unwrap()]);
    sh("exiftool", &["-q", "-overwrite_original", "-DateTimeOriginal=2024:05:06 07:08:09", "-Orientation#=6", f.to_str().unwrap()]);
    f
}

fn wait(id: u64) -> JobStatus {
    let t = Instant::now();
    loop {
        let s = ops::get_job(id).unwrap().status();
        if matches!(s.state, "done" | "failed" | "cancelled") {
            return s;
        }
        assert!(t.elapsed() < Duration::from_secs(240), "завдання зависло");
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn convert(paths: &[&Path], o: Opts) -> JobStatus {
    let id = convert::start(paths.iter().map(|p| p.to_path_buf()).collect(), o).unwrap();
    wait(id)
}

fn opts(target: &str) -> Opts {
    Opts { target: target.into(), ..Default::default() }
}

fn leftovers(d: &Path) -> Vec<String> {
    fs::read_dir(d).unwrap().filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.starts_with(".rlconv-")).collect()
}

fn ffprobe(f: &Path, entries: &str) -> String {
    out("ffprobe", &["-v", "error", "-show_entries", entries, "-of", "default=nw=1", f.to_str().unwrap()])
}

/// Converts one file and checks: result exists, original unchanged byte for byte, no temporary files left.
fn check_one(src: &Path, target: &str, o: Opts) -> PathBuf {
    let before = fs::read(src).unwrap();
    let s = convert(&[src], Opts { target: target.into(), ..o });
    assert_eq!(s.state, "done", "{}: {:?}", src.display(), s.error);
    assert_eq!(s.pairs.len(), 1);
    let dest = PathBuf::from(&s.pairs[0].1);
    assert!(dest.exists(), "{}", dest.display());
    assert_eq!(fs::read(src).unwrap(), before, "оригінал змінився: {}", src.display());
    assert!(leftovers(src.parent().unwrap()).is_empty(), "лишилися тимчасові файли");
    dest
}

fn is_jpeg(f: &Path) -> bool {
    fs::read(f).unwrap().starts_with(&[0xFF, 0xD8, 0xFF])
}
fn is_png(f: &Path) -> bool {
    fs::read(f).unwrap().starts_with(b"\x89PNG")
}

#[test]
fn menu_only_offers_what_fits() {
    let d = lab("menu");
    for n in ["a.HEIC", "b.mov", "c.pdf", "d.wav", "e.txt"] {
        fs::write(d.join(n), b"x").unwrap();
    }
    let ids = |names: &[&str]| -> Vec<(String, usize)> {
        convert::targets(&names.iter().map(|n| d.join(n)).collect::<Vec<_>>()).into_iter().map(|t| (t.id, t.count)).collect()
    };
    assert_eq!(ids(&["a.HEIC"]), vec![("jpg".into(), 1), ("png".into(), 1), ("pdf".into(), 1)]);
    let v: Vec<String> = ids(&["b.mov"]).into_iter().map(|x| x.0).collect();
    assert_eq!(v, ["light", "shrink", "mp3", "wav", "audio_copy", "text"], "T25: меню за задачами, без проксі");
    assert_eq!(ids(&["d.wav"]), vec![("mp3".into(), 1), ("stem_voice".into(), 1), ("stem_minus".into(), 1), ("stem_drums".into(), 1), ("denoise".into(), 1), ("speed".into(), 1), ("text".into(), 1)], "wav у wav не пропонується");
    assert_eq!(ids(&["c.pdf"]).len(), 4, "стиснути, сторінки, у JPG, у PNG (один PDF не збирається)");
    assert!(ids(&["e.txt"]).is_empty());
    let mixed = ids(&["a.HEIC", "b.mov", "e.txt"]);
    assert!(mixed.contains(&("jpg".into(), 1)) && mixed.contains(&("mp3".into(), 1)));
    assert!(convert::start(vec![d.join("e.txt")], opts("jpg")).is_err());
    assert!(convert::start(vec![d.join("b.mov")], opts("shrink")).is_err(), "без МБ не стискає");
}

#[test]
fn free_names_with_brackets() {
    let d = lab("names");
    assert_eq!(convert::free_name(&d, "a", "jpg"), d.join("a.jpg"));
    fs::write(d.join("a.jpg"), b"x").unwrap();
    fs::write(d.join("a (2).jpg"), b"x").unwrap();
    assert_eq!(convert::free_name(&d, "a", "jpg"), d.join("a (3).jpg"));
}

#[test]
fn every_picture_format_to_jpg() {
    let d = lab("formats");
    let base = base_jpeg(&d);
    let b = base.to_str().unwrap();
    sh("sips", &["-s", "format", "heic", b, "--out", &p(&d, "photo.heic")]);
    fs::copy(d.join("photo.heic"), d.join("photo2.heif")).unwrap();
    sh("magick", &[b, &p(&d, "pic.webp")]);
    sh("heif-enc", &["-A", "-o", &p(&d, "pic.avif"), b]);
    sh("magick", &[b, "-compress", "lzw", &p(&d, "scan.tiff")]);
    sh("exiftool", &["-q", "-overwrite_original", "-tagsFromFile", b, "-DateTimeOriginal", "-Orientation", &p(&d, "scan.tiff")]);
    sh("magick", &[b, &p(&d, "layout.psd")]);
    sh("magick", &[b, &p(&d, "old.bmp")]);
    sh("magick", &["-delay", "10", b, "-size", "400x300", "xc:black", &p(&d, "anim.gif")]);
    fs::write(d.join("logo.svg"), r##"<svg xmlns="http://www.w3.org/2000/svg" width="200" height="100"><rect width="200" height="100" fill="#f4b43c"/></svg>"##).unwrap();
    for n in ["photo.heic", "photo2.heif", "pic.webp", "pic.avif", "scan.tiff", "layout.psd", "old.bmp", "anim.gif", "logo.svg"] {
        let src = d.join(n);
        let dest = check_one(&src, "jpg", Opts::default());
        assert!(is_jpeg(&dest), "{n}: не JPEG");
        assert_eq!(dest.extension().unwrap(), "jpg");
        assert!(out("sips", &["-g", "profile", dest.to_str().unwrap()]).contains("sRGB"), "{n}: не sRGB");
        // modification time follows the original
        let (a, b) = (fs::metadata(&src).unwrap().modified().unwrap(), fs::metadata(&dest).unwrap().modified().unwrap());
        assert_eq!(a.duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(), b.duration_since(std::time::UNIX_EPOCH).unwrap().as_secs(), "{n}: дата файлу");
    }
    // shooting date and orientation survive (formats that carry EXIF)
    for n in ["photo.jpg", "photo2.jpg", "scan.jpg"] {
        let tags = out("exiftool", &["-s", "-DateTimeOriginal", "-Orientation", &p(&d, n)]);
        assert!(tags.contains("2024:05:06 07:08:09"), "{n}: дата зйомки загубилась: {tags}");
        assert!(tags.contains("Rotate 90 CW"), "{n}: орієнтація загубилась: {tags}");
    }
    // GIF: the first frame (red-blue gradient), not the black second one
    let px = out("magick", &[&p(&d, "anim.jpg"), "-format", "%[pixel:p{200,150}]", "info:"]);
    assert!(!px.contains("srgb(0,0,0)"), "GIF: узято не перший кадр ({px})");
}

#[test]
fn pictures_to_png_quality_and_size() {
    let d = lab("png");
    let base = base_jpeg(&d);
    sh("sips", &["-s", "format", "heic", base.to_str().unwrap(), "--out", &p(&d, "a.heic")]);
    let png = check_one(&d.join("a.heic"), "png", Opts::default());
    assert!(is_png(&png));
    assert!(out("exiftool", &["-s", "-DateTimeOriginal", png.to_str().unwrap()]).contains("2024:05:06"), "PNG: дата зйомки");
    // longest side 100: 400×300 → 100×75; a bigger limit never enlarges
    let small = check_one(&d.join("a.heic"), "jpg", Opts { max_side: 100, ..Default::default() });
    assert_eq!(convert::pixel_size(&small), Some((100, 75)));
    let same = check_one(&d.join("a.heic"), "jpg", Opts { max_side: 5000, ..Default::default() });
    assert_eq!(convert::pixel_size(&same), Some((400, 300)));
    // quality: 30 % is much smaller than 95 %
    let noisy = d.join("noise.png");
    sh("magick", &["-size", "600x400", "plasma:", noisy.to_str().unwrap()]);
    let lo = check_one(&noisy, "jpg", Opts { quality: 30, ..Default::default() });
    let hi = check_one(&noisy, "jpg", Opts { quality: 95, ..Default::default() });
    assert!(fs::metadata(&lo).unwrap().len() * 2 < fs::metadata(&hi).unwrap().len(), "якість не діє");
    // a transparent PNG becomes JPG on white
    let alpha = d.join("alpha.png");
    sh("magick", &["-size", "100x100", "xc:none", "-fill", "red", "-draw", "circle 50,50 50,20", alpha.to_str().unwrap()]);
    let j = check_one(&alpha, "jpg", Opts::default());
    assert!(out("magick", &[j.to_str().unwrap(), "-format", "%[pixel:p{2,2}]", "info:"]).contains("255,255,255"));
}

#[test]
fn names_never_overwrite() {
    let d = lab("conflict");
    let base = base_jpeg(&d);
    let a = check_one(&base, "jpg", Opts::default());
    assert_eq!(a, d.join("base (2).jpg"), "оригінал base.jpg не перезаписано");
    let b = check_one(&base, "jpg", Opts::default());
    assert_eq!(b, d.join("base (3).jpg"));
    // two different pictures with one name convert in parallel into a.jpg and a (2).jpg
    sh("magick", &[base.to_str().unwrap(), &p(&d, "x.webp")]);
    sh("magick", &[base.to_str().unwrap(), &p(&d, "x.bmp")]);
    let s = convert(&[&d.join("x.webp"), &d.join("x.bmp")], Opts { target: "jpg".into(), parallel: 2, ..Default::default() });
    assert_eq!(s.state, "done");
    assert!(d.join("x.jpg").exists() && d.join("x (2).jpg").exists());
}

#[test]
fn batch_in_parallel_and_one_bad_file() {
    let d = lab("batch");
    let base = base_jpeg(&d);
    let mut srcs = Vec::new();
    for i in 0..6 {
        let f = d.join(format!("p{i}.webp"));
        sh("magick", &[base.to_str().unwrap(), f.to_str().unwrap()]);
        srcs.push(f);
    }
    fs::write(d.join("broken.heic"), b"not a picture at all").unwrap();
    srcs.push(d.join("broken.heic"));
    fs::write(d.join("notes.txt"), b"skip me").unwrap();
    srcs.push(d.join("notes.txt"));
    let refs: Vec<&Path> = srcs.iter().map(|p| p.as_path()).collect();
    let s = convert(&refs, Opts { target: "jpg".into(), parallel: 3, ..Default::default() });
    assert_eq!(s.state, "failed");
    assert_eq!(s.total_files, 7, "текстовий файл пропущено");
    assert_eq!(s.done_files, 6);
    assert_eq!(s.pairs.len(), 6);
    let e = s.error.unwrap();
    assert!(e.contains("Готово 6 з 7") && e.contains("broken.heic"), "{e}");
    assert!(!d.join("broken.jpg").exists());
    assert!(leftovers(&d).is_empty());
    assert_eq!(fs::read(d.join("broken.heic")).unwrap(), b"not a picture at all");
}

/// A short test video: 1280×720 (or `size`) test pattern with a tone.
fn test_video(d: &Path, name: &str, secs: u32, size: &str, audio: bool) -> PathBuf {
    let f = d.join(name);
    let dur = secs.to_string();
    let src = format!("testsrc2=size={size}:rate=25:duration={dur}");
    let mut a = vec!["-v", "error", "-y", "-f", "lavfi", "-i", &src];
    let tone = format!("sine=frequency=440:duration={dur}");
    if audio {
        a.extend(["-f", "lavfi", "-i", &tone]);
    }
    a.extend(["-c:v", "libx264", "-preset", "ultrafast", "-crf", "18", "-pix_fmt", "yuv420p"]);
    if audio {
        a.extend(["-c:a", "aac", "-shortest"]);
    }
    a.push(f.to_str().unwrap());
    sh("ffmpeg", &a);
    f
}

#[test]
fn video_for_telegram_and_proxies() {
    let d = lab("video");
    let v = test_video(&d, "clip.mov", 2, "2560x1440", true);
    let tg = check_one(&v, "telegram", Opts::default());
    assert_eq!(tg.file_name().unwrap(), "clip (Telegram).mp4");
    let info = ffprobe(&tg, "stream=codec_name,width,height");
    assert!(info.contains("codec_name=h264") && info.contains("codec_name=aac"), "{info}");
    assert!(info.contains("width=1920") && info.contains("height=1080"), "≤1080p: {info}");
    let px = check_one(&v, "proxy", Opts::default());
    assert_eq!(px.file_name().unwrap(), "clip (проксі).mov");
    let info = ffprobe(&px, "stream=codec_name,profile,height");
    assert!(info.contains("codec_name=prores") && info.contains("Proxy"), "{info}");
    let px2 = check_one(&v, "proxy", Opts { proxy: "h264".into(), ..Default::default() });
    let info = ffprobe(&px2, "stream=codec_name,height");
    assert!(info.contains("codec_name=h264") && info.contains("height=720"), "{info}");
    // a vertical phone video stays vertical: 1080×1920 box
    let tall = test_video(&d, "phone.mp4", 1, "1440x2560", false);
    let tg = check_one(&tall, "telegram", Opts::default());
    let info = ffprobe(&tg, "stream=width,height");
    assert!(info.contains("width=1080") && info.contains("height=1920"), "{info}");
    // small videos are not enlarged
    let small = test_video(&d, "small.mp4", 1, "640x360", false);
    let info = ffprobe(&check_one(&small, "telegram", Opts::default()), "stream=width");
    assert!(info.contains("width=640"), "{info}");
}

#[test]
fn shrink_to_megabytes() {
    let d = lab("shrink");
    // a heavy noisy clip, ~several MB
    let f = d.join("big.mp4");
    sh("ffmpeg", &["-v", "error", "-y", "-f", "lavfi", "-i", "nullsrc=size=1280x720:rate=25:duration=6,geq=random(1)*255:128:128", "-f", "lavfi", "-i", "sine=duration=6", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "10", "-c:a", "aac", "-shortest", f.to_str().unwrap()]);
    let size = fs::metadata(&f).unwrap().len();
    assert!(size > 3_000_000, "тестове відео замале: {size}");
    let r = check_one(&f, "shrink", Opts { mb: 1, ..Default::default() });
    assert_eq!(r.file_name().unwrap(), "big (до 1 МБ).mp4");
    let got = fs::metadata(&r).unwrap().len();
    assert!(got <= 1_000_000 && got > 300_000, "розмір {got}");
    // already small enough / too long for the size → a clear error, nothing written
    let s = convert(&[&r], Opts { target: "shrink".into(), mb: 5, ..Default::default() });
    assert_eq!(s.state, "failed");
    assert!(s.error.unwrap().contains("уже менший"));
    assert!(convert::shrink_bitrate(1, 3600.0, true).unwrap_err().contains("не влізе"));
    assert!(convert::shrink_bitrate(10, 60.0, true).unwrap() > 1_000_000);
}

#[test]
fn sound_out_of_video_and_audio() {
    let d = lab("sound");
    let v = test_video(&d, "talk.mov", 2, "640x360", true);
    let mp3 = check_one(&v, "mp3", Opts::default());
    assert_eq!(mp3.file_name().unwrap(), "talk.mp3");
    assert!(ffprobe(&mp3, "stream=codec_name").contains("codec_name=mp3"));
    let wav = check_one(&v, "wav", Opts::default());
    let info = ffprobe(&wav, "stream=codec_name:format=duration");
    assert!(info.contains("pcm_s16le"), "{info}");
    let w2 = check_one(&wav, "mp3", Opts::default());
    assert_eq!(w2.file_name().unwrap(), "talk (2).mp3");
    // no sound → a clear error
    let mute = test_video(&d, "mute.mp4", 1, "320x240", false);
    let s = convert(&[&mute], opts("mp3"));
    assert_eq!(s.state, "failed");
    assert!(s.error.unwrap().contains("нема звуку"));
}

#[test]
fn pictures_into_one_pdf_and_back() {
    let d = lab("pdf");
    let base = base_jpeg(&d);
    sh("sips", &["-s", "format", "heic", base.to_str().unwrap(), "--out", &p(&d, "1.heic")]);
    sh("magick", &[base.to_str().unwrap(), &p(&d, "2.webp")]);
    sh("magick", &["-size", "300x600", "xc:green", &p(&d, "3.png")]);
    let srcs = [d.join("1.heic"), d.join("2.webp"), d.join("3.png")];
    let before: Vec<Vec<u8>> = srcs.iter().map(|s| fs::read(s).unwrap()).collect();
    let refs: Vec<&Path> = srcs.iter().map(|p| p.as_path()).collect();
    let s = convert(&refs, opts("pdf"));
    assert_eq!(s.state, "done", "{:?}", s.error);
    assert_eq!(s.pairs.len(), 1, "один PDF");
    let pdf = PathBuf::from(&s.pairs[0].1);
    let dir_name = d.file_name().unwrap().to_string_lossy().into_owned();
    assert_eq!(pdf, d.join(format!("{dir_name}.pdf")));
    let info = out("pdfinfo", &[pdf.to_str().unwrap()]);
    assert!(info.contains("Pages:           3"), "{info}");
    assert!(info.contains("842"), "сторінка A4 за довгою стороною: {info}");
    for (s, b) in srcs.iter().zip(&before) {
        assert_eq!(&fs::read(s).unwrap(), b);
    }
    assert!(leftovers(&d).is_empty());
    // PDF → pictures: a folder of pages
    let folder = check_one(&pdf, "pages_jpg", Opts { dpi: 72, ..Default::default() });
    assert_eq!(folder.file_name().unwrap().to_string_lossy(), format!("{dir_name} (сторінки)"));
    let mut pages: Vec<String> = fs::read_dir(&folder).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
    pages.sort();
    assert_eq!(pages, ["стор-1.jpg", "стор-2.jpg", "стор-3.jpg"]);
    assert!(is_jpeg(&folder.join("стор-1.jpg")));
    let png = check_one(&pdf, "pages_png", Opts::default());
    assert!(is_png(&png.join("стор-1.png")));
}

#[test]
fn cancel_stops_and_cleans_up() {
    let d = lab("cancel");
    let v = test_video(&d, "long.mp4", 40, "1920x1080", true);
    let before = fs::read(&v).unwrap();
    let id = convert::start(vec![v.clone()], opts("proxy")).unwrap();
    let t = Instant::now();
    loop {
        let s = ops::get_job(id).unwrap().status();
        if s.current.first().is_some_and(|c| c.frac > 0.02) {
            assert!(s.done_bytes > 0, "прогрес у байтах");
            break;
        }
        assert!(t.elapsed() < Duration::from_secs(60), "прогрес не з'явився");
        std::thread::sleep(Duration::from_millis(20));
    }
    ops::cancel_job(id);
    let s = wait(id);
    assert_eq!(s.state, "cancelled");
    assert!(s.pairs.is_empty());
    assert!(!d.join("long (проксі).mov").exists());
    assert!(leftovers(&d).is_empty(), "{:?}", leftovers(&d));
    assert_eq!(fs::read(&v).unwrap(), before);
}

#[test]
fn camera_raw_sample() {
    let Ok(sample) = std::env::var("RUSTLIFT_RAW_SAMPLE") else {
        eprintln!("RUSTLIFT_RAW_SAMPLE не задано — RAW камери пропущено");
        return;
    };
    let d = lab("raw");
    let src = d.join(Path::new(&sample).file_name().unwrap());
    fs::copy(&sample, &src).unwrap();
    let dest = check_one(&src, "jpg", Opts { max_side: 2000, ..Default::default() });
    assert!(is_jpeg(&dest));
    let (w, h) = convert::pixel_size(&dest).unwrap();
    assert_eq!(w.max(h), 2000);
    let _ = fs::remove_dir_all(&d);
}

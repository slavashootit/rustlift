//! Conversion jobs (T14, T25): pictures to JPG/PNG, video lightened to 1080p/720p (HDR → SDR through AVFoundation),
//! squeezed to a size limit in two passes (optionally trimmed), sound out of video (MP3/WAV/as is), speech to text
//! (Parakeet, offline), pictures and PDFs into one PDF, PDF shrink and page edits, PDF pages into pictures. A conversion is an ordinary job of `ops` (progress, cancel,
//! undo). The result lands next to the original under a free name ("a.jpg", "a (2).jpg"); the original is only
//! ever read: every tool writes to a hidden temporary file of ours, which is then renamed.

use crate::ops::{self, Job};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::Duration;

pub const IMAGE: &[&str] = &[
    "heic", "heif", "hif", "webp", "avif", "tif", "tiff", "psd", "cr2", "cr3", "nef", "arw", "dng", "raf", "orf",
    "rw2", "svg", "bmp", "gif", "jpg", "jpeg", "png",
];
pub const VIDEO: &[&str] =
    &["mov", "mp4", "m4v", "mxf", "mkv", "avi", "mts", "m2ts", "webm", "mpg", "mpeg", "3gp", "insv", "lrv", "hevc"];
pub const AUDIO: &[&str] = &["wav", "mp3", "aac", "m4a", "flac", "aif", "aiff", "ogg", "opus"];

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Sort {
    Image,
    Video,
    Audio,
    Pdf,
    Other,
}

pub fn ext_of(p: &Path) -> String {
    p.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
}

pub fn sort_of(p: &Path) -> Sort {
    let e = ext_of(p);
    if IMAGE.contains(&e.as_str()) {
        Sort::Image
    } else if VIDEO.contains(&e.as_str()) {
        Sort::Video
    } else if AUDIO.contains(&e.as_str()) {
        Sort::Audio
    } else if e == "pdf" {
        Sort::Pdf
    } else {
        Sort::Other
    }
}

/// Every conversion the window can offer, in menu order: (id, group, title). Named by the task, not the format (T25).
pub const TARGETS: &[(&str, &str, &str)] = &[
    ("jpg", "image", "У JPG"),
    ("png", "image", "У PNG"),
    ("pdf", "image", "Зібрати в один PDF"),
    ("light", "video", "Полегшити"),
    ("shrink", "video", "Стиснути, щоб влізло"),
    ("mp3", "audio", "Звук у MP3"),
    ("wav", "audio", "Звук у WAV"),
    ("audio_copy", "audio", "Звук як є, без перекодування"),
    ("stem_voice", "stems", "Голос окремо"),
    ("stem_minus", "stems", "Мінус (без голосу)"),
    ("stem_drums", "stems", "Барабани + решта (2 файли)"),
    ("denoise", "speed", "Прибрати шум з голосу"),
    ("speed", "speed", "Змінити швидкість"),
    ("text", "text", "У текст (.txt і .srt)"),
    ("pdf_shrink", "pdf", "Стиснути PDF"),
    ("pdf_pages", "pdf", "Сторінки PDF: залишити, прибрати, повернути"),
    ("pages_jpg", "pdf", "Сторінки PDF у JPG"),
    ("pages_png", "pdf", "Сторінки PDF у PNG"),
];

/// Still work (old saved choices, tests, the terminal example) but are not offered in the menu:
/// proxies are made in Resolve, "telegram" became "light" at 1080p.
pub const HIDDEN: &[&str] = &["telegram", "proxy"];

pub fn applies(target: &str, p: &Path) -> bool {
    if p.is_dir() {
        return false;
    }
    let (s, e) = (sort_of(p), ext_of(p));
    match target {
        "jpg" | "png" => s == Sort::Image,
        "pdf" => s == Sort::Image || s == Sort::Pdf,
        "telegram" | "proxy" | "shrink" | "light" | "audio_copy" => s == Sort::Video,
        "mp3" | "wav" => s == Sort::Video || (s == Sort::Audio && e != target),
        "text" => s == Sort::Video || s == Sort::Audio,
        "speed" | "stem_voice" | "stem_minus" | "stem_drums" | "denoise" => s == Sort::Audio,
        "pages_jpg" | "pages_png" | "pdf_shrink" | "pdf_pages" => s == Sort::Pdf,
        _ => false,
    }
}

#[derive(Serialize, Debug, PartialEq)]
pub struct TargetInfo {
    pub id: String,
    pub group: String,
    pub title: String,
    /// How many of the given files this conversion takes.
    pub count: usize,
}

/// Conversions that fit at least one of `paths` (only those go into the menu).
pub fn targets(paths: &[PathBuf]) -> Vec<TargetInfo> {
    TARGETS
        .iter()
        .filter_map(|(id, group, title)| {
            let count = paths.iter().filter(|p| applies(id, p)).count();
            // Joining needs a picture, or at least two PDFs (one PDF into one PDF is nothing).
            let pdfs = paths.iter().filter(|p| sort_of(p) == Sort::Pdf && !p.is_dir()).count();
            let count = if *id == "pdf" && count == pdfs && pdfs < 2 { 0 } else { count };
            (count > 0).then(|| TargetInfo { id: id.to_string(), group: group.to_string(), title: title.to_string(), count })
        })
        .collect()
}

#[derive(Deserialize, Serialize, Clone, Debug, Default)]
#[serde(default)]
pub struct Opts {
    pub target: String,
    /// JPG quality 1–100 (0 → 90).
    pub quality: u8,
    /// Longest side in pixels; 0 → keep the size (never enlarges).
    pub max_side: u32,
    /// Proxy codec: "prores" (ProRes Proxy, ≤1080p) or "h264" (720p).
    pub proxy: String,
    /// "Стиснути до N МБ".
    pub mb: u32,
    /// PDF pages to pictures, dots per inch (0 → 150).
    pub dpi: u32,
    /// Files at once; 0 → by kind (pictures several, video one).
    pub parallel: usize,
    /// "Полегшити": the frame height, 1080 or 720 (0 → 1080).
    pub height: u32,
    /// Trim, seconds from the start; 0 → from the start / to the end.
    pub from: f64,
    pub to: f64,
    /// "Стиснути PDF": "mail" (150 dpi) or "strong" (96 dpi).
    pub pdf_level: String,
    /// "Зібрати в один PDF": "photo" (page = the picture, long side 842 pt) or "a4" (A4 with margins).
    pub page: String,
    /// "Сторінки": page numbers like "1-3, 7"; mode "keep", "drop" or "rotate" (90° clockwise).
    pub pages: String,
    pub pages_mode: String,
    /// "Зібрати в один PDF": the file name (empty → the folder's name, or the file's for one).
    pub name: String,
    /// "Змінити швидкість": times, 0.25–4.
    pub speed: f64,
    /// false → the tone stays (time stretch); true → pitch moves with the speed, like a record.
    pub shift_pitch: bool,
    /// "Прибрати шум": how much of the cleaned voice, 1–100 % (0 → 100).
    pub strength: u8,
}

impl Opts {
    fn q(&self) -> u8 {
        if self.quality == 0 { 90 } else { self.quality.min(100) }
    }
}

/// A tool by name: Homebrew first (a Finder-started app has a bare PATH), then the system, then PATH.
pub fn tool(name: &str) -> Option<PathBuf> {
    let mut c: Vec<PathBuf> =
        ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin"].iter().map(|d| Path::new(d).join(name)).collect();
    if let Ok(home) = std::env::var("HOME") {
        c.push(Path::new(&home).join(".local/bin").join(name)); // uv tools (parakeet-mlx)
    }
    if let Ok(path) = std::env::var("PATH") {
        c.extend(path.split(':').map(|d| Path::new(d).join(name)));
    }
    c.into_iter().find(|p| p.is_file())
}

fn need(name: &str) -> Result<PathBuf, String> {
    tool(name).ok_or_else(|| format!("немає програми {name} — постав її в Налаштуваннях (⌘,) → Додатково (або brew install {})", brew_name(name)))
}

fn brew_name(t: &str) -> &str {
    match t {
        "ffmpeg" | "ffprobe" => "ffmpeg",
        "magick" => "imagemagick",
        "heif-convert" => "libheif",
        "rsvg-convert" => "librsvg",
        "pdftoppm" | "pdfinfo" => "poppler",
        "gs" => "ghostscript",
        "parakeet-mlx" => "parakeet-mlx; краще: uv tool install --python 3.13 parakeet-mlx",
        _ => t,
    }
}

// ---------- names ----------

fn reserve_lock() -> &'static Mutex<()> {
    static L: OnceLock<Mutex<()>> = OnceLock::new();
    L.get_or_init(|| Mutex::new(()))
}

/// "a.jpg" free → it; taken → "a (2).jpg", "a (3).jpg" …  (`ext` empty → a folder name).
pub fn free_name(dir: &Path, stem: &str, ext: &str) -> PathBuf {
    let mk = |n: u32| {
        let base = if n == 1 { stem.to_string() } else { format!("{stem} ({n})") };
        dir.join(if ext.is_empty() { base } else { format!("{base}.{ext}") })
    };
    (1..).map(mk).find(|p| fs::symlink_metadata(p).is_err()).expect("infinite range")
}

static TMP_N: AtomicU64 = AtomicU64::new(1);

/// A hidden temporary path of ours in `dir` (same disk, so the final step is a rename).
fn tmp_in(dir: &Path, ext: &str) -> PathBuf {
    let n = TMP_N.fetch_add(1, Ordering::Relaxed);
    dir.join(format!(".rlconv-{}-{n}{}{ext}", std::process::id(), if ext.is_empty() { "" } else { "." }))
}

fn is_ours(p: &Path) -> bool {
    p.file_name().is_some_and(|n| n.to_string_lossy().starts_with(".rlconv-"))
}

/// Moves our finished temporary file (or folder) to a free final name; keeps the source's modification time.
fn publish(tmp: &Path, dir: &Path, stem: &str, ext: &str, src: &Path) -> Result<PathBuf, String> {
    let _g = reserve_lock().lock().unwrap();
    let dest = free_name(dir, stem, ext);
    fs::rename(tmp, &dest).map_err(|e| format!("не вдалося назвати {}: {e}", dest.display()))?;
    if let (Ok(t), true) = (fs::metadata(src).and_then(|m| m.modified()), dest.is_file())
        && let Ok(f) = fs::File::options().write(true).open(&dest)
    {
        let _ = f.set_modified(t);
    }
    Ok(dest)
}

fn cleanup(p: &Path) {
    if is_ours(p) {
        let _ = if p.is_dir() { fs::remove_dir_all(p) } else { fs::remove_file(p) };
    }
}

fn stem_of(p: &Path) -> String {
    p.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "файл".into())
}

// ---------- running tools ----------

/// Runs a tool; every output line (stdout and stderr) goes to `on_line`. Cancel kills the tool.
/// Error text: the last meaningful lines of stderr.
fn exec(job: &Job, cmd: &mut Command, on_line: &(dyn Fn(&str) + Sync)) -> Result<(), String> {
    let prog = Path::new(cmd.get_program()).file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(|e| format!("не запустився {prog}: {e}"))?;
    let (out, err) = (child.stdout.take().expect("piped"), child.stderr.take().expect("piped"));
    thread::scope(|s| {
        s.spawn(move || {
            for l in BufReader::new(out).lines().map_while(Result::ok) {
                on_line(&l);
            }
        });
        let eh = s.spawn(move || {
            let mut tail: Vec<String> = Vec::new();
            for l in BufReader::new(err).lines().map_while(Result::ok) {
                on_line(&l);
                if !l.trim().is_empty() {
                    tail.push(l);
                    if tail.len() > 4 {
                        tail.remove(0);
                    }
                }
            }
            tail.join(" · ")
        });
        let status = loop {
            if job.is_cancelled() {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            match child.try_wait() {
                Ok(Some(st)) => break Some(st),
                Ok(None) => thread::sleep(Duration::from_millis(30)),
                Err(_) => break None,
            }
        };
        let tail = eh.join().unwrap_or_default();
        match status {
            None => Err("скасовано".to_string()),
            Some(st) if st.success() => Ok(()),
            Some(st) => Err(if tail.is_empty() { format!("{prog} завершився з кодом {}", st.code().unwrap_or(-1)) } else { format!("{prog}: {tail}") }),
        }
    })
}

fn quiet(job: &Job, cmd: &mut Command) -> Result<(), String> {
    exec(job, cmd, &|_| {})
}

fn nonempty(p: &Path) -> bool {
    fs::metadata(p).is_ok_and(|m| m.len() > 0 || m.is_dir())
}

// ---------- pictures ----------

const SRGB: &str = "/System/Library/ColorSync/Profiles/sRGB Profile.icc";

/// (width, height) through sips, None when it cannot read the picture.
pub fn pixel_size(p: &Path) -> Option<(u32, u32)> {
    let out = Command::new(tool("sips")?).args(["-g", "pixelWidth", "-g", "pixelHeight"]).arg(p).output().ok()?;
    let s = String::from_utf8_lossy(&out.stdout);
    let get = |k: &str| s.lines().find_map(|l| l.trim().strip_prefix(k).and_then(|v| v.trim().parse::<u32>().ok()));
    Some((get("pixelWidth:")?, get("pixelHeight:")?)).filter(|(w, h)| *w > 0 && *h > 0)
}

/// sips: format, quality, longest side (never enlarges), sRGB. `--out` always: sips without it rewrites the input.
fn sips_to(job: &Job, src: &Path, out: &Path, fmt: &str, o: &Opts) -> Result<(), String> {
    debug_assert!(is_ours(out));
    let sips = need("sips")?;
    let mut c = Command::new(sips);
    c.args(["-s", "format", fmt]);
    if fmt == "jpeg" {
        c.args(["-s", "formatOptions", &o.q().to_string()]);
    }
    if o.max_side > 0 && pixel_size(src).is_some_and(|(w, h)| w.max(h) > o.max_side) {
        c.args(["-Z", &o.max_side.to_string()]);
    }
    if Path::new(SRGB).exists() {
        c.args(["-m", SRGB]);
    }
    c.arg(src).arg("--out").arg(out);
    quiet(job, &mut c)?;
    if nonempty(out) { Ok(()) } else { Err("sips нічого не записав".into()) }
}

/// One picture into `out` (our temporary file, ".jpg" or ".png"): sips first, then the fallbacks.
fn picture(job: &Job, src: &Path, out: &Path, png: bool, o: &Opts) -> Result<(), String> {
    let fmt = if png { "png" } else { "jpeg" };
    let mut errs = Vec::new();
    match sips_to(job, src, out, fmt, o) {
        Ok(()) => return Ok(()),
        Err(e) if job.is_cancelled() => return Err(e),
        Err(e) => errs.push(e),
    }
    cleanup(out);
    let e = ext_of(src);
    let dir = out.parent().unwrap_or(Path::new("."));
    // A fallback writes a lossless PNG of ours, then sips does format, size and colour from it.
    let mid = tmp_in(dir, "png");
    let via = |cmd: Option<Command>| -> Option<Result<(), String>> {
        let mut cmd = cmd?;
        let r = quiet(job, &mut cmd).and_then(|_| if nonempty(&mid) { Ok(()) } else { Err("порожній результат".into()) });
        let r = r.and_then(|_| sips_to(job, &mid, out, fmt, o));
        cleanup(&mid);
        Some(r)
    };
    let tries: Vec<Option<Command>> = vec![
        (["heic", "heif", "hif", "avif"].contains(&e.as_str())).then(|| tool("heif-convert")).flatten().map(|t| {
            let mut c = Command::new(t);
            c.arg(src).arg(&mid);
            c
        }),
        (e == "svg").then(|| tool("rsvg-convert")).flatten().map(|t| {
            let mut c = Command::new(t);
            c.args(["-f", "png", "-o"]).arg(&mid).arg(src);
            c
        }),
        tool("magick").map(|t| {
            let mut c = Command::new(t);
            c.arg(format!("{}[0]", src.display())).args(["-auto-orient", "-colorspace", "sRGB"]).arg(&mid);
            c
        }),
    ];
    for t in tries {
        match via(t) {
            Some(Ok(())) => return Ok(()),
            Some(Err(e)) => {
                cleanup(out);
                if job.is_cancelled() {
                    return Err(e);
                }
                errs.push(e)
            }
            None => {}
        }
    }
    Err(format!("не вдалося прочитати картинку ({})", errs.join("; ")))
}

// ---------- video and sound ----------

#[derive(Default, Debug)]
pub struct Probe {
    pub duration: f64,
    pub has_audio: bool,
    pub audio_bits: u32,
    pub audio_codec: String,
    pub sample_rate: u32,
    /// HLG or PQ video: needs a real HDR → SDR conversion, or it comes out washed out.
    pub hdr: bool,
}

pub fn probe(p: &Path) -> Result<Probe, String> {
    let ff = need("ffprobe")?;
    let out = Command::new(ff)
        .args([
            "-v",
            "error",
            "-show_entries",
            "format=duration:stream=codec_type,codec_name,sample_rate,color_transfer,bits_per_raw_sample,bits_per_sample",
            "-of",
            "json",
        ])
        .arg(p)
        .output()
        .map_err(|e| e.to_string())?;
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).map_err(|_| "ffprobe не прочитав файл".to_string())?;
    let mut r = Probe { duration: v["format"]["duration"].as_str().and_then(|s| s.parse().ok()).unwrap_or(0.0), ..Default::default() };
    let mut seen_video = false;
    for s in v["streams"].as_array().into_iter().flatten() {
        if s["codec_type"] == "audio" && !r.has_audio {
            r.has_audio = true;
            let num = |k: &str| s[k].as_str().and_then(|x| x.parse::<u32>().ok()).or_else(|| s[k].as_u64().map(|x| x as u32));
            r.audio_bits = num("bits_per_raw_sample").filter(|b| *b > 0).or(num("bits_per_sample")).unwrap_or(0);
            r.audio_codec = s["codec_name"].as_str().unwrap_or_default().to_string();
            r.sample_rate = num("sample_rate").unwrap_or(0);
        }
        if s["codec_type"] == "video" && !seen_video {
            seen_video = true;
            r.hdr = matches!(s["color_transfer"].as_str(), Some("arib-std-b67" | "smpte2084"));
        }
    }
    Ok(r)
}

/// Scale into a box (landscape w×h, portrait h×w), never up, even sizes.
fn fit(w: u32, h: u32) -> String {
    format!(
        "scale='if(gte(iw,ih),min({w},iw),min({h},iw))':'if(gte(iw,ih),min({h},ih),min({w},ih))':force_original_aspect_ratio=decrease:force_divisible_by=2"
    )
}

/// ffmpeg with progress into the job (fraction of `dur`). `pre` goes before `-i` (fast seek).
/// `out` None → the arguments end with their own output (two-pass first pass to /dev/null).
fn ffmpeg_with(
    job: &Job,
    pre: &[String],
    src: &Path,
    args: &[String],
    out: Option<&Path>,
    dur: f64,
    report: &(dyn Fn(f64) + Sync),
) -> Result<(), String> {
    let mut c = Command::new(need("ffmpeg")?);
    c.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-nostats", "-progress", "pipe:1", "-y"]).args(pre).arg("-i").arg(src);
    c.args(args);
    if let Some(o) = out {
        debug_assert!(is_ours(o));
        c.arg(o);
    }
    exec(job, &mut c, &|l: &str| {
        if let Some(us) = l.strip_prefix("out_time_us=").and_then(|v| v.trim().parse::<f64>().ok())
            && dur > 0.0
        {
            report((us / 1_000_000.0 / dur).clamp(0.0, 1.0));
        }
    })?;
    match out {
        Some(o) if !nonempty(o) => Err("ffmpeg нічого не записав".into()),
        _ => Ok(()),
    }
}

fn ffmpeg(job: &Job, src: &Path, args: &[String], out: &Path, dur: f64, report: &(dyn Fn(f64) + Sync)) -> Result<(), String> {
    ffmpeg_with(job, &[], src, args, Some(out), dur, report)
}

fn s(v: &[&str]) -> Vec<String> {
    v.iter().map(|x| x.to_string()).collect()
}

fn audio_args(p: &Probe) -> Vec<String> {
    if p.has_audio { s(&["-map", "0:a:0", "-c:a", "aac", "-b:a", "128k", "-ac", "2"]) } else { vec![] }
}

/// Progress of one stage mapped into [a, b] of the whole.
fn part<'a>(report: &'a (dyn Fn(f64) + Sync), a: f64, b: f64) -> impl Fn(f64) + Sync + 'a {
    move |f: f64| report(a + (b - a) * f.clamp(0.0, 1.0))
}

/// The trimmed piece: (start, length); length 0 → to the end. Errors when "from/to" do not fit the video.
pub fn trim_of(o: &Opts, duration: f64) -> Result<(f64, f64), String> {
    let from = o.from.max(0.0);
    if duration > 0.0 && from >= duration {
        return Err(format!("початок {} — після кінця відео ({})", clock(from), clock(duration)));
    }
    if o.to <= 0.0 {
        return Ok((from, 0.0));
    }
    if o.to <= from {
        return Err("«до» має бути пізніше за «з»".into());
    }
    let end = if duration > 0.0 { o.to.min(duration) } else { o.to };
    Ok((from, end - from))
}

/// "1:02:03", "1:20" or "80" → seconds; empty → 0.
pub fn parse_clock(t: &str) -> Option<f64> {
    let t = t.trim().replace(',', ".");
    if t.is_empty() {
        return Some(0.0);
    }
    let mut total = 0.0;
    for part in t.split(':') {
        let v: f64 = part.trim().parse().ok()?;
        if v < 0.0 {
            return None;
        }
        total = total * 60.0 + v;
    }
    Some(total)
}

pub fn clock(sec: f64) -> String {
    let s = sec.round() as u64;
    if s >= 3600 { format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60) } else { format!("{}:{:02}", s / 60, s % 60) }
}

/// HDR (HLG/PQ) → SDR Rec.709 through AVFoundation (`avconvert`): ffmpeg here has no zscale, and a plain 8-bit
/// encode of HDR looks washed out. Trims too. Writes an intermediate .mov of ours in `dir`.
fn hdr_to_sdr(job: &Job, src: &Path, dir: &Path, start: f64, len: f64, report: &(dyn Fn(f64) + Sync)) -> Result<PathBuf, String> {
    let av = need("avconvert")?;
    let mid = tmp_in(dir, "mov");
    let mut c = Command::new(av);
    c.args(["--preset", "PresetHighestQuality", "--progress", "--source"]).arg(src).arg("--output").arg(&mid);
    if start > 0.0 {
        c.args(["--start", &format!("{start:.3}")]);
    }
    if len > 0.0 {
        c.args(["--duration", &format!("{len:.3}")]);
    }
    let r = exec(job, &mut c, &|l: &str| {
        // "avconvert progress:  45.00% complete" (lines may come joined by \r)
        if let Some(v) = l.rsplit("progress:").next().and_then(|x| x.trim().split('%').next()).and_then(|x| x.trim().parse::<f64>().ok()) {
            report(v / 100.0);
        }
    })
    .and_then(|_| if nonempty(&mid) { Ok(()) } else { Err("avconvert нічого не записав".into()) });
    match r {
        Ok(()) => Ok(mid),
        Err(e) => {
            cleanup(&mid);
            Err(format!("HDR → SDR: {e}"))
        }
    }
}

/// A video source ready for an 8-bit encode: HDR goes through `hdr_to_sdr` first (taking the trim with it).
/// Returns (source, pre-input args, length, our intermediate to remove).
fn sdr_source(
    job: &Job,
    src: &Path,
    p: &Probe,
    o: &Opts,
    dir: &Path,
    report: &(dyn Fn(f64) + Sync),
) -> Result<(PathBuf, Vec<String>, f64, Option<PathBuf>), String> {
    let (start, len) = trim_of(o, p.duration)?;
    let length = if len > 0.0 { len } else { (p.duration - start).max(0.0) };
    if p.hdr {
        let mid = hdr_to_sdr(job, src, dir, start, len, report)?;
        return Ok((mid.clone(), vec![], length, Some(mid)));
    }
    let mut pre = vec![];
    if start > 0.0 {
        pre.extend(s(&["-ss", &format!("{start:.3}")]));
    }
    if len > 0.0 {
        pre.extend(s(&["-t", &format!("{len:.3}")]));
    }
    Ok((src.to_path_buf(), pre, length, None))
}

// ---------- the job ----------

/// One unit of work: one file, or (for "pdf") all pictures together.
pub struct Item {
    pub srcs: Vec<PathBuf>,
    pub bytes: u64,
}

/// Starts a conversion of `paths` (files that do not fit the target are skipped) as an ordinary job.
pub fn start(paths: Vec<PathBuf>, o: Opts) -> Result<u64, String> {
    let items = plan(&paths, &o)?;
    let (id, job) = ops::register_job();
    job.describe("перетворення", &paths);
    thread::spawn(move || {
        let r = run(&job, items, &o);
        job.finish(r);
    });
    Ok(id)
}

pub fn plan(paths: &[PathBuf], o: &Opts) -> Result<Vec<Item>, String> {
    if !TARGETS.iter().any(|t| t.0 == o.target) && !HIDDEN.contains(&o.target.as_str()) {
        return Err(format!("невідоме перетворення «{}»", o.target));
    }
    if o.target == "shrink" && o.mb == 0 {
        return Err("вкажи розмір у МБ".into());
    }
    if o.target == "pdf_pages" && o.pages.trim().is_empty() {
        return Err("вкажи сторінки, наприклад «1-3, 7»".into());
    }
    if o.target == "speed" && (!(0.25..=4.0).contains(&o.speed) || (o.speed - 1.0).abs() < 0.001) {
        return Err("швидкість — від 0,25 до 4, крім 1".into());
    }
    let fit: Vec<PathBuf> = paths.iter().filter(|p| applies(&o.target, p)).cloned().collect();
    if fit.is_empty() {
        return Err("серед вибраних нема файлів для цього перетворення".into());
    }
    let size = |p: &Path| fs::metadata(p).map(|m| m.len()).unwrap_or(0);
    Ok(if o.target == "pdf" {
        vec![Item { bytes: fit.iter().map(|p| size(p)).sum(), srcs: fit }]
    } else {
        fit.into_iter().map(|p| Item { bytes: size(&p), srcs: vec![p] }).collect()
    })
}

/// Runs a conversion on the calling thread (tests use this directly).
pub fn run(job: &Job, items: Vec<Item>, o: &Opts) -> Result<(), String> {
    job.total_files.store(items.len() as u64, Ordering::Relaxed);
    job.total_bytes.store(items.iter().map(|i| i.bytes).sum(), Ordering::Relaxed);
    job.begin();
    let workers = if o.parallel > 0 {
        o.parallel
    } else {
        match o.target.as_str() {
            "jpg" | "png" => thread::available_parallelism().map(|n| n.get() / 2).unwrap_or(2).clamp(1, 4),
            "mp3" | "wav" | "audio_copy" | "speed" | "pdf_pages" => 2,
            _ => 1,
        }
    }
    .min(items.len().max(1));
    let next = AtomicUsize::new(0);
    let finished = AtomicU64::new(0);
    let errors: Mutex<Vec<String>> = Mutex::new(Vec::new());
    let items = Arc::new(items);
    thread::scope(|sc| {
        for _ in 0..workers {
            sc.spawn(|| {
                loop {
                    if job.is_cancelled() {
                        break;
                    }
                    let i = next.fetch_add(1, Ordering::Relaxed);
                    let Some(it) = items.get(i) else { break };
                    let first = &it.srcs[0];
                    job.set_item(first, Some(0.0));
                    let report = |f: f64| {
                        job.set_item(first, Some(f));
                        job.done_bytes
                            .store(finished.load(Ordering::Relaxed) + (f.clamp(0.0, 1.0) * it.bytes as f64) as u64, Ordering::Relaxed);
                    };
                    let r = one(job, it, o, &report);
                    job.set_item(first, None);
                    finished.fetch_add(it.bytes, Ordering::Relaxed);
                    job.done_bytes.store(finished.load(Ordering::Relaxed), Ordering::Relaxed);
                    match r {
                        Ok((src, dest)) => {
                            job.push_pair(&src, &dest);
                            job.done_files.fetch_add(1, Ordering::Relaxed);
                        }
                        Err(e) if !job.is_cancelled() => {
                            let name = first.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                            errors.lock().unwrap().push(format!("{name}: {e}"));
                        }
                        Err(_) => {}
                    }
                }
            });
        }
    });
    if job.is_cancelled() {
        return Err("скасовано".into());
    }
    let errs = errors.into_inner().unwrap();
    if errs.is_empty() {
        Ok(())
    } else {
        let done = job.done_files.load(Ordering::Relaxed);
        Err(format!("Готово {done} з {}. Не вдалося: {}", items.len(), errs.join("; ")))
    }
}

/// Converts one item; returns (source, result) for the job's undo list.
fn one(job: &Job, it: &Item, o: &Opts, report: &(dyn Fn(f64) + Sync)) -> Result<(PathBuf, PathBuf), String> {
    let src = &it.srcs[0];
    let dir = src.parent().ok_or("шлях без теки")?.to_path_buf();
    let stem = stem_of(src);
    let t = o.target.as_str();
    let with_tmp = |ext: &str, f: &dyn Fn(&Path) -> Result<(), String>, name: &str| -> Result<(PathBuf, PathBuf), String> {
        let tmp = tmp_in(&dir, ext);
        let r = f(&tmp).and_then(|_| publish(&tmp, &dir, name, ext, src));
        cleanup(&tmp);
        r.map(|d| (src.clone(), d))
    };
    match t {
        "jpg" | "png" => with_tmp(t, &|tmp| picture(job, src, tmp, t == "png", o), &stem),
        "pdf" => {
            let name = if !o.name.trim().is_empty() {
                o.name.trim().trim_end_matches(".pdf").replace('/', "-")
            } else if it.srcs.len() == 1 {
                stem.clone()
            } else {
                dir.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "картинки".into())
            };
            with_tmp("pdf", &|tmp| join_pdf(job, &it.srcs, tmp, o, report), &name)
        }
        "telegram" | "proxy" | "shrink" | "light" => {
            let p = probe(src)?;
            let h = if o.height == 720 { 720 } else { 1080 };
            let (name, ext) = match t {
                "telegram" => (format!("{stem} (Telegram)"), "mp4"),
                "light" => (format!("{stem} ({h}p)"), "mp4"),
                "proxy" if o.proxy == "h264" => (format!("{stem} (проксі)"), "mp4"),
                "proxy" => (format!("{stem} (проксі)"), "mov"),
                _ => (format!("{stem} (до {} МБ)", o.mb), "mp4"),
            };
            with_tmp(ext, &|tmp| video(job, src, tmp, t, &p, o, report), &name)
        }
        "mp3" | "wav" => {
            let p = probe(src)?;
            if !p.has_audio {
                return Err("тут нема звуку".into());
            }
            let codec: Vec<String> = if t == "mp3" {
                s(&["-c:a", "libmp3lame", "-q:a", "2"])
            } else if p.audio_bits > 16 {
                s(&["-c:a", "pcm_s24le"])
            } else {
                s(&["-c:a", "pcm_s16le"])
            };
            let mut a = s(&["-vn", "-map", "0:a:0", "-map_metadata", "0"]);
            a.extend(codec);
            with_tmp(t, &|tmp| ffmpeg(job, src, &a, tmp, p.duration, report), &stem)
        }
        "audio_copy" => {
            let p = probe(src)?;
            if !p.has_audio {
                return Err("тут нема звуку".into());
            }
            let ext = copy_ext(&p.audio_codec);
            // WAV holds only little-endian PCM: Sony's big-endian LPCM is rewritten losslessly, the rest is copied.
            let codec = match p.audio_codec.as_str() {
                c if c.starts_with("pcm_") && c.ends_with("be") => if p.audio_bits > 16 { "pcm_s24le" } else { "pcm_s16le" },
                _ => "copy",
            };
            let a = s(&["-vn", "-map", "0:a:0", "-map_metadata", "0", "-c:a", codec]);
            with_tmp(ext, &|tmp| ffmpeg(job, src, &a, tmp, p.duration, report), &stem)
        }
        "speed" => {
            let p = probe(src)?;
            if !p.has_audio {
                return Err("тут нема звуку".into());
            }
            let ext = ext_of(src);
            let mut a = s(&["-vn", "-map", "0:a:0", "-map_metadata", "0", "-af"]);
            a.push(speed_filter(o.speed, o.shift_pitch, p.sample_rate)?);
            a.extend(same_codec(&ext, &p));
            let name = format!("{stem} ({}×)", speed_label(o.speed));
            with_tmp(&ext, &|tmp| ffmpeg(job, src, &a, tmp, p.duration / o.speed, report), &name)
        }
        "stem_voice" | "stem_minus" | "stem_drums" | "denoise" => stems(job, src, &dir, &stem, o, report),
        "text" => to_text(job, src, &dir, &stem, report),
        "pdf_shrink" => {
            let strong = o.pdf_level == "strong";
            with_tmp("pdf", &|tmp| pdf_shrink(job, src, tmp, strong, report), &format!("{stem} (легше)"))
        }
        "pdf_pages" => {
            let total = pdf_page_count(src)?;
            let list = parse_pages(&o.pages, total)?;
            let spec = pages_spec(&list);
            let name = match o.pages_mode.as_str() {
                "drop" => format!("{stem} (без стор. {spec})"),
                "rotate" => format!("{stem} (повернуто)"),
                _ => format!("{stem} (стор. {spec})"),
            };
            with_tmp("pdf", &|tmp| pdf_edit_pages(job, src, tmp, &list, total, &o.pages_mode), &name)
        }
        "pages_jpg" | "pages_png" => {
            let ext = if t == "pages_png" { "png" } else { "jpg" };
            with_tmp("", &|tmp| pdf_pages(job, src, tmp, ext == "png", o, report), &format!("{stem} (сторінки)"))
        }
        _ => Err("невідоме перетворення".into()),
    }
}

/// 1.25 → "1,25", 2.0 → "2".
pub fn speed_label(k: f64) -> String {
    let t = format!("{k:.3}");
    t.trim_end_matches('0').trim_end_matches('.').replace('.', ",")
}

/// The ffmpeg audio filter for a speed change.
fn speed_filter(k: f64, shift_pitch: bool, rate: u32) -> Result<String, String> {
    if shift_pitch {
        if rate == 0 {
            return Err("невідома частота звуку".into());
        }
        return Ok(format!("asetrate={},aresample={rate}", (rate as f64 * k).round() as u64));
    }
    // one atempo is clean within 0.5…2; beyond that two equal steps
    Ok(if (0.5..=2.0).contains(&k) { format!("atempo={k}") } else { format!("atempo={0},atempo={0}", k.sqrt()) })
}

/// Encoder arguments that keep the file in its own format (a filtered stream cannot be copied).
fn same_codec(ext: &str, p: &Probe) -> Vec<String> {
    let deep = p.audio_bits > 16;
    match ext {
        "mp3" => s(&["-c:a", "libmp3lame", "-q:a", "0"]),
        "m4a" if p.audio_codec == "alac" => s(&["-c:a", "alac"]),
        "m4a" | "aac" => s(&["-c:a", "aac", "-b:a", "256k"]),
        "flac" => s(&["-c:a", "flac", "-sample_fmt", if deep { "s32" } else { "s16" }]),
        "ogg" if p.audio_codec == "vorbis" => s(&["-c:a", "vorbis", "-strict", "-2", "-q:a", "6", "-ac", "2"]),
        "ogg" | "opus" => s(&["-c:a", "libopus", "-b:a", "160k"]),
        "aif" | "aiff" => s(&["-c:a", if deep { "pcm_s24be" } else { "pcm_s16be" }]),
        _ if p.audio_codec.starts_with("pcm_f") => s(&["-c:a", "pcm_f32le"]),
        _ => s(&["-c:a", if deep { "pcm_s24le" } else { "pcm_s16le" }]),
    }
}

/// The container for a sound stream copied as is.
pub fn copy_ext(codec: &str) -> &'static str {
    match codec {
        "aac" | "alac" => "m4a",
        "mp3" => "mp3",
        "opus" => "opus",
        "flac" => "flac",
        c if c.starts_with("pcm_") => "wav",
        _ => "mka",
    }
}

fn video(job: &Job, src: &Path, out: &Path, t: &str, p: &Probe, o: &Opts, report: &(dyn Fn(f64) + Sync)) -> Result<(), String> {
    let dir = out.parent().unwrap_or(Path::new("."));
    if t == "shrink" {
        return shrink(job, src, out, p, o, report);
    }
    if t == "proxy" {
        let mut a = s(&["-map", "0:v:0", "-map_metadata", "0"]);
        if o.proxy == "h264" {
            a.extend(s(&["-vf", &fit(1280, 720), "-c:v", "libx264", "-preset", "veryfast", "-crf", "22", "-g", "15", "-pix_fmt", "yuv420p"]));
            a.extend(audio_args(p));
        } else {
            a.extend(s(&["-vf", &fit(1920, 1080), "-c:v", "prores_ks", "-profile:v", "0", "-vendor", "apl0", "-pix_fmt", "yuv422p10le"]));
            if p.has_audio {
                a.extend(s(&["-map", "0:a:0", "-c:a", "pcm_s16le"]));
            }
        }
        return ffmpeg(job, src, &a, out, p.duration, report);
    }
    // "light" and the old "telegram": H.264 CRF 23 into 1080p (or 720p), HDR → SDR first.
    let (w, h) = if t == "light" && o.height == 720 { (1280, 720) } else { (1920, 1080) };
    let split = if p.hdr { 0.5 } else { 0.0 };
    let first = part(report, 0.0, split);
    let (from, pre, length, mid) = sdr_source(job, src, p, o, dir, &first)?;
    let mut a = s(&["-map", "0:v:0", "-map_metadata", "0"]);
    a.extend(s(&["-vf", &fit(w, h), "-c:v", "libx264", "-preset", "medium", "-crf", "23", "-pix_fmt", "yuv420p"]));
    a.extend(s(&["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"]));
    a.extend(audio_args(p));
    a.extend(s(&["-movflags", "+faststart"]));
    let r = ffmpeg_with(job, &pre, &from, &a, Some(out), length, &part(report, split, 1.0));
    if let Some(m) = mid {
        cleanup(&m);
    }
    r
}

/// Size for "до N МБ": MB here is 1 000 000 bytes, as Telegram and most services count it.
pub fn shrink_bitrate(mb: u32, duration: f64, has_audio: bool) -> Result<u64, String> {
    if duration <= 0.0 {
        return Err("невідома тривалість відео".into());
    }
    let budget = mb as f64 * 1_000_000.0 * 8.0 * 0.97; // container slack; two-pass hits the target closely
    let audio = if has_audio { 128_000.0 } else { 0.0 };
    let v = budget / duration - audio;
    if v < 100_000.0 {
        let need = ((100_000.0 + audio) * duration / 8.0 / 0.97 / 1_000_000.0).ceil();
        return Err(format!("до {mb} МБ не влізе: відео задовге (треба хоча б {need} МБ, або обріж)"));
    }
    Ok(v as u64)
}

/// Frame box for a video bitrate: a small budget looks better smaller than blocky at 1080p.
fn box_for(vb: u64) -> (u32, u32) {
    if vb >= 2_500_000 {
        (1920, 1080)
    } else if vb >= 1_000_000 {
        (1280, 720)
    } else {
        (960, 540)
    }
}

/// "Стиснути, щоб влізло": two-pass x264 into N MB (optionally trimmed; HDR → SDR first).
fn shrink(job: &Job, src: &Path, out: &Path, p: &Probe, o: &Opts, report: &(dyn Fn(f64) + Sync)) -> Result<(), String> {
    let limit = o.mb as u64 * 1_000_000;
    let trimmed = o.from > 0.0 || o.to > 0.0;
    if !trimmed && fs::metadata(src).map(|m| m.len()).unwrap_or(0) <= limit {
        return Err(format!("файл уже менший за {} МБ", o.mb));
    }
    let (_, len0) = trim_of(o, p.duration)?;
    let length0 = if len0 > 0.0 { len0 } else { (p.duration - o.from.max(0.0)).max(0.0) };
    // before any HDR work: a clear "не влізе" at once; never above 50 Mbit/s (a tiny clip would ask for absurd rates)
    let mut vb = shrink_bitrate(o.mb, length0, p.has_audio)?.min(50_000_000);
    let dir = out.parent().unwrap_or(Path::new("."));
    let hdr_part = if p.hdr { 0.34 } else { 0.0 };
    let (from, pre, length, mid) = sdr_source(job, src, p, o, dir, &part(report, 0.0, hdr_part))?;
    let log = tmp_in(dir, "pass");
    let log_files = || [format!("{}-0.log", log.display()), format!("{}-0.log.mbtree", log.display()), format!("{}-0.log.temp", log.display()), format!("{}-0.log.mbtree.temp", log.display())];
    let r = (|| {
        for attempt in 0..2 {
            let (w, h) = box_for(vb);
            let b = vb.to_string();
            let max = (vb * 3 / 2).to_string();
            let buf = (vb * 2).to_string();
            let mut v = s(&["-map", "0:v:0", "-vf", &fit(w, h), "-c:v", "libx264", "-preset", "medium", "-b:v", &b, "-maxrate", &max, "-bufsize", &buf, "-pix_fmt", "yuv420p"]);
            v.extend(s(&["-passlogfile", &log.to_string_lossy()]));
            let span = (1.0 - hdr_part) / 2.0;
            let mut a1 = v.clone();
            a1.extend(s(&["-pass", "1", "-an", "-f", "null", "/dev/null"]));
            ffmpeg_with(job, &pre, &from, &a1, None, length, &part(report, hdr_part, hdr_part + span))?;
            let mut a2 = s(&["-map_metadata", "0"]);
            a2.extend(v);
            a2.extend(s(&["-pass", "2", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"]));
            a2.extend(audio_args(p));
            a2.extend(s(&["-movflags", "+faststart"]));
            ffmpeg_with(job, &pre, &from, &a2, Some(out), length, &part(report, hdr_part + span, 1.0))?;
            let got = fs::metadata(out).map(|m| m.len()).unwrap_or(u64::MAX);
            if got <= limit {
                return Ok(());
            }
            if attempt == 0 {
                vb = (vb as f64 * limit as f64 / got as f64 * 0.9) as u64;
                let _ = fs::remove_file(out);
            }
        }
        Err(format!("не вдалося вкласти в {} МБ", o.mb))
    })();
    for f in log_files() {
        let _ = fs::remove_file(f);
    }
    if let Some(m) = mid {
        cleanup(&m);
    }
    r
}

// ---------- stems and noise (T32) ----------

const STEMS_PY: &str = include_str!("stems.py");

/// The python of one of the engines in ~/.local/share/rustlift-stems ("sep": separation, "cv": noise).
pub fn stems_python(env: &str) -> Option<PathBuf> {
    let p = Path::new(&std::env::var("HOME").ok()?).join(".local/share/rustlift-stems").join(env).join("bin/python");
    p.is_file().then_some(p)
}

/// "Голос", "Мінус", "Барабани" and noise removal: ffmpeg → WAV → local neural model → WAV next to the original.
fn stems(job: &Job, src: &Path, dir: &Path, stem: &str, o: &Opts, report: &(dyn Fn(f64) + Sync)) -> Result<(PathBuf, PathBuf), String> {
    let denoise = o.target == "denoise";
    let mode = o.target.strip_prefix("stem_").unwrap_or("denoise");
    let py = stems_python(if denoise { "cv" } else { "sep" }).ok_or("не встановлено рушій доріжок — постав його в Налаштуваннях (⌘,) → Додатково (≈ 3,5 ГБ)")?;
    if !probe(src)?.has_audio {
        return Err("тут нема звуку".into());
    }
    // one model in memory at a time, also across separate jobs
    static ONE: Mutex<()> = Mutex::new(());
    let _turn = loop {
        match ONE.try_lock() {
            Ok(g) => break g,
            Err(std::sync::TryLockError::Poisoned(p)) => break p.into_inner(),
            Err(_) if job.is_cancelled() => return Err("скасовано".into()),
            Err(_) => thread::sleep(Duration::from_millis(100)),
        }
    };
    let work = tmp_in(dir, "");
    fs::create_dir(&work).map_err(|e| e.to_string())?;
    let r = (|| {
        let wav = work.join("in.wav");
        let mut c = Command::new(need("ffmpeg")?);
        c.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i"]).arg(src);
        c.args(["-vn", "-map", "0:a:0", "-c:a", "pcm_s24le", "-ar", if denoise { "48000" } else { "44100" }]);
        // the separation models take stereo
        if !denoise {
            c.args(["-ac", "2"]);
        }
        quiet(job, c.arg(&wav))?;
        let script = work.join("stems.py");
        fs::write(&script, STEMS_PY).map_err(|e| e.to_string())?;
        let mut c = Command::new(py);
        c.arg(&script).arg(mode).arg(&wav).arg(&work);
        c.arg(if o.strength == 0 { "100".to_string() } else { o.strength.min(100).to_string() });
        // a Finder-started app has a bare PATH; the engines call ffmpeg themselves
        c.env("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin");
        exec(job, &mut c, &|l: &str| {
            if let Some(f) = l.strip_prefix("P ").and_then(|v| v.parse::<f64>().ok()) {
                report(f);
            }
        })?;
        let made: &[(&str, &str)] = match mode {
            "voice" => &[("voice", "голос")],
            "minus" => &[("minus", "мінус")],
            "drums" => &[("drums", "барабани"), ("nodrums", "без барабанів")],
            _ => &[("denoised", "без шуму")],
        };
        if let Some((missing, _)) = made.iter().find(|(f, _)| !nonempty(&work.join(format!("{f}.wav")))) {
            return Err(format!("модель не записала «{missing}»"));
        }
        let mut first = None;
        for (file, label) in made {
            let d = publish(&work.join(format!("{file}.wav")), dir, &format!("{stem} ({label})"), "wav", src)?;
            if first.is_none() {
                first = Some(d);
            } else {
                job.push_pair(src, &d);
            }
        }
        Ok((src.to_path_buf(), first.ok_or("порожньо")?))
    })();
    let _ = fs::remove_dir_all(&work);
    r
}

// ---------- speech to text ----------

/// Parakeet v3 locally (no internet): ffmpeg → 16 kHz mono WAV → parakeet-mlx → "назва.txt" + "назва.srt".
fn to_text(job: &Job, src: &Path, dir: &Path, stem: &str, report: &(dyn Fn(f64) + Sync)) -> Result<(PathBuf, PathBuf), String> {
    let pk = need("parakeet-mlx")?;
    let p = probe(src)?;
    if !p.has_audio {
        return Err("тут нема звуку".into());
    }
    let work = tmp_in(dir, "");
    fs::create_dir(&work).map_err(|e| e.to_string())?;
    let r = (|| {
        let wav = work.join("a.wav");
        let mut c = Command::new(need("ffmpeg")?);
        c.args(["-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i"]).arg(src);
        c.args(["-vn", "-map", "0:a:0", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le"]).arg(&wav);
        quiet(job, &mut c)?;
        report(0.15);
        let mut c = Command::new(pk);
        let model = std::env::var("HOME").map(|h| Path::new(&h).join(".local/share/models/parakeet-tdt-0.6b-v3")).ok();
        if let Some(m) = model.filter(|m| m.join("model.safetensors").exists()) {
            c.arg("--model").arg(m);
        }
        c.args(["--output-format", "all", "--output-dir"]).arg(&work).arg(&wav);
        // a Finder-started app has a bare PATH; parakeet may call ffmpeg itself
        c.env("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin");
        quiet(job, &mut c)?;
        let (txt, srt) = (work.join("a.txt"), work.join("a.srt"));
        if !nonempty(&txt) {
            return Err("мови не почув".to_string());
        }
        report(0.95);
        let t = publish(&txt, dir, stem, "txt", src)?;
        if nonempty(&srt) {
            let sr = publish(&srt, dir, stem, "srt", src)?;
            job.push_pair(src, &sr);
        }
        Ok((src.to_path_buf(), t))
    })();
    let _ = fs::remove_dir_all(&work);
    r
}

// ---------- PDF ----------

pub fn pdf_page_count(p: &Path) -> Result<u32, String> {
    let out = Command::new(need("pdfinfo")?).arg(p).output().map_err(|e| e.to_string())?;
    let t = String::from_utf8_lossy(&out.stdout);
    t.lines().find_map(|l| l.strip_prefix("Pages:").and_then(|v| v.trim().parse().ok())).ok_or_else(|| "не прочитав PDF".to_string())
}

fn pdf_encrypted(p: &Path) -> bool {
    // qpdf --is-encrypted: exit 0 = encrypted, 2 = not
    tool("qpdf").and_then(|q| Command::new(q).arg("--is-encrypted").arg(p).status().ok()).is_some_and(|s| s.code() == Some(0))
}

/// "1-3, 7" → [1, 2, 3, 7] (sorted, unique), every number within 1..=total.
pub fn parse_pages(spec: &str, total: u32) -> Result<Vec<u32>, String> {
    let mut v: Vec<u32> = Vec::new();
    for part in spec.split([',', ';', ' ']).map(str::trim).filter(|x| !x.is_empty()) {
        let (a, b) = match part.split_once(['-', '–', '—']) {
            Some((a, b)) => (a.trim(), b.trim()),
            None => (part, part),
        };
        let a: u32 = a.parse().map_err(|_| format!("не розумію «{part}»"))?;
        let b: u32 = if b.is_empty() { total } else { b.parse().map_err(|_| format!("не розумію «{part}»"))? };
        if a == 0 || b < a {
            return Err(format!("не розумію «{part}»"));
        }
        if b > total {
            return Err(format!("у PDF лише {total} стор., а вказано {b}"));
        }
        v.extend(a..=b);
    }
    v.sort_unstable();
    v.dedup();
    if v.is_empty() { Err("вкажи сторінки, наприклад «1-3, 7»".into()) } else { Ok(v) }
}

/// [1,2,3,7] → "1-3,7".
pub fn pages_spec(list: &[u32]) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut i = 0;
    while i < list.len() {
        let mut j = i;
        while j + 1 < list.len() && list[j + 1] == list[j] + 1 {
            j += 1;
        }
        out.push(if j > i { format!("{}-{}", list[i], list[j]) } else { list[i].to_string() });
        i = j + 1;
    }
    out.join(",")
}

fn pdf_edit_pages(job: &Job, src: &Path, out: &Path, list: &[u32], total: u32, mode: &str) -> Result<(), String> {
    let q = need("qpdf")?;
    let mut c = Command::new(q);
    match mode {
        "rotate" => {
            c.arg(src).arg(out).arg(format!("--rotate=+90:{}", pages_spec(list)));
        }
        _ => {
            let keep: Vec<u32> = if mode == "drop" { (1..=total).filter(|n| !list.contains(n)).collect() } else { list.to_vec() };
            if keep.is_empty() {
                return Err("не можна прибрати всі сторінки".into());
            }
            c.arg(src).args(["--pages", "."]).arg(pages_spec(&keep)).arg("--").arg(out);
        }
    }
    // exit 3 = done with warnings
    match quiet(job, &mut c) {
        Err(e) if !nonempty(out) || job.is_cancelled() => Err(e),
        _ => Ok(()),
    }
}

/// Ghostscript re-writes the PDF with pictures at 150 dpi ("mail") or 96 dpi ("strong"); text stays text.
/// Not at least 5 % smaller → no new file ("already compressed").
fn pdf_shrink(job: &Job, src: &Path, out: &Path, strong: bool, report: &(dyn Fn(f64) + Sync)) -> Result<(), String> {
    let gs = need("gs")?;
    if pdf_encrypted(src) {
        return Err("PDF під паролем — спершу зніми пароль".into());
    }
    let total = pdf_page_count(src).unwrap_or(0) as f64;
    let mut c = Command::new(gs);
    let preset = if strong { "-dPDFSETTINGS=/screen" } else { "-dPDFSETTINGS=/ebook" };
    c.args(["-sDEVICE=pdfwrite", "-dCompatibilityLevel=1.5", preset, "-dDetectDuplicateImages=true"]);
    c.args(["-dNOPAUSE", "-dBATCH", "-dSAFER"]);
    if strong {
        for k in ["Color", "Gray"] {
            c.arg(format!("-d{k}ImageResolution=96")).arg(format!("-dDownsample{k}Images=true"));
        }
    }
    c.arg(format!("-sOutputFile={}", out.display())).arg(src);
    exec(job, &mut c, &|l: &str| {
        if let Some(n) = l.strip_prefix("Page ").and_then(|v| v.trim().parse::<f64>().ok())
            && total > 0.0
        {
            report(n / total);
        }
    })?;
    if !nonempty(out) {
        return Err("ghostscript нічого не записав".into());
    }
    let (a, b) = (fs::metadata(src).map(|m| m.len()).unwrap_or(0), fs::metadata(out).map(|m| m.len()).unwrap_or(u64::MAX));
    if b as f64 > a as f64 * 0.95 {
        return Err("вже стиснутий — легше не вийде".into());
    }
    Ok(())
}

/// One picture into a one-page PDF: page = the picture (long side 842 pt) or A4 with 24 pt margins, turned the
/// picture's way.
fn picture_page(job: &Job, src: &Path, out: &Path, a4: bool, o: &Opts) -> Result<(), String> {
    let magick = need("magick")?;
    let dir = out.parent().unwrap_or(Path::new("."));
    let jpg = tmp_in(dir, "jpg");
    let r = (|| {
        picture(job, src, &jpg, false, o)?;
        let (w, h) = pixel_size(&jpg).ok_or("не прочитав розмір картинки")?;
        let mut c = Command::new(magick);
        if a4 {
            // 150 dpi: A4 = 1240 × 1754 px, margins 24 pt = 50 px
            let (pw, ph) = if w > h { (1754, 1240) } else { (1240, 1754) };
            c.args(["-units", "PixelsPerInch"]).arg(&jpg);
            c.args(["-resize", &format!("{}x{}>", pw - 100, ph - 100), "-background", "white", "-gravity", "center"]);
            c.args(["-extent", &format!("{pw}x{ph}"), "-set", "density", "150"]);
        } else {
            let dpi = w.max(h) as f64 / 842.0 * 72.0;
            c.args(["-units", "PixelsPerInch"]).arg(&jpg).args(["-set", "density", &format!("{dpi:.3}")]);
        }
        c.args(["-compress", "jpeg", "-quality", &o.q().to_string()]).arg(format!("pdf:{}", out.display()));
        quiet(job, &mut c)?;
        if nonempty(out) { Ok(()) } else { Err("сторінка не записалась".to_string()) }
    })();
    cleanup(&jpg);
    r
}

/// Pictures and PDFs into one PDF, in the order given (the panel's order).
fn join_pdf(job: &Job, srcs: &[PathBuf], out: &Path, o: &Opts, report: &(dyn Fn(f64) + Sync)) -> Result<(), String> {
    let qpdf = need("qpdf")?;
    let dir = out.parent().unwrap_or(Path::new("."));
    let a4 = o.page == "a4";
    let mut tmps: Vec<PathBuf> = Vec::new();
    let r = (|| {
        let mut parts: Vec<PathBuf> = Vec::new();
        for (i, src) in srcs.iter().enumerate() {
            if sort_of(src) == Sort::Pdf {
                if pdf_encrypted(src) {
                    return Err(format!("{} під паролем", src.file_name().map(|n| n.to_string_lossy()).unwrap_or_default()));
                }
                parts.push(src.clone());
            } else {
                let t = tmp_in(dir, "pdf");
                tmps.push(t.clone());
                picture_page(job, src, &t, a4, o)?;
                parts.push(t);
            }
            report((i + 1) as f64 / (srcs.len() + 1) as f64);
        }
        let mut c = Command::new(qpdf);
        c.args(["--empty", "--pages"]).args(&parts).arg("--").arg(out);
        match quiet(job, &mut c) {
            Err(e) if !nonempty(out) || job.is_cancelled() => Err(e),
            _ => Ok(()),
        }
    })();
    tmps.iter().for_each(|t| cleanup(t));
    r
}

/// PDF pages into a folder of pictures "стор-01.jpg" … (our temporary folder, renamed by the caller).
fn pdf_pages(job: &Job, src: &Path, out_dir: &Path, png: bool, o: &Opts, report: &(dyn Fn(f64) + Sync)) -> Result<(), String> {
    let pdftoppm = need("pdftoppm")?;
    fs::create_dir(out_dir).map_err(|e| e.to_string())?;
    let mut c = Command::new(pdftoppm);
    c.args(["-progress", "-r", &(if o.dpi == 0 { 150 } else { o.dpi }).to_string()]);
    if png {
        c.arg("-png");
    } else {
        c.args(["-jpeg", "-jpegopt", &format!("quality={}", o.q())]);
    }
    if o.max_side > 0 {
        c.args(["-scale-to", &o.max_side.to_string()]);
    }
    c.arg(src).arg(out_dir.join("стор"));
    // -progress prints "page total file" for every page.
    exec(job, &mut c, &|l: &str| {
        let n: Vec<f64> = l.split_whitespace().take(2).filter_map(|x| x.parse().ok()).collect();
        if n.len() == 2 && n[1] > 0.0 {
            report(n[0] / n[1]);
        }
    })?;
    let any = fs::read_dir(out_dir).map(|d| d.count() > 0).unwrap_or(false);
    if any { Ok(()) } else { Err("жодної сторінки".into()) }
}

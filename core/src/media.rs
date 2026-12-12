//! Media metadata via ffprobe: parallel, with timeouts and an on-disk cache.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct MediaInfo {
    pub path: String,
    /// "video", "audio", "image" or "" when unknown.
    pub kind: String,
    pub duration: f64,
    pub width: u32,
    pub height: u32,
    pub fps: f64,
    pub vfr: bool,
    pub codec: String,
    pub bitrate: u64,
    pub audio: String,
    pub bit_depth: u8,
    pub hdr: String,
    pub error: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct CacheEntry {
    size: u64,
    mtime: i64,
    info: MediaInfo,
}

struct Cache {
    file: Option<PathBuf>,
    map: HashMap<String, CacheEntry>,
    dirty: bool,
}

fn cache() -> &'static Mutex<Cache> {
    static C: OnceLock<Mutex<Cache>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(Cache { file: None, map: HashMap::new(), dirty: false }))
}

/// Points the cache at a file and loads it (no-op if already loaded from that file).
pub fn use_cache_file(path: &Path) {
    let mut c = cache().lock().unwrap();
    if c.file.as_deref() == Some(path) {
        return;
    }
    c.map = fs::read(path).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    c.file = Some(path.to_path_buf());
    c.dirty = false;
}

fn save_cache() {
    let mut c = cache().lock().unwrap();
    let Some(file) = c.file.clone() else { return };
    if !c.dirty {
        return;
    }
    // Forget files that no longer exist so the cache does not grow forever.
    c.map.retain(|p, _| Path::new(p).exists());
    if let Some(dir) = file.parent() {
        let _ = fs::create_dir_all(dir);
    }
    if let Ok(bytes) = serde_json::to_vec(&c.map) {
        let tmp = file.with_extension("json.tmp");
        if fs::write(&tmp, bytes).is_ok() && fs::rename(&tmp, &file).is_ok() {
            c.dirty = false;
        }
    }
}

fn stamp(p: &Path) -> Option<(u64, i64)> {
    fs::metadata(p).ok().map(|m| (m.len(), m.mtime()))
}

pub fn ffprobe_path() -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> =
        ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"].iter().map(PathBuf::from).collect();
    if let Ok(path) = std::env::var("PATH") {
        candidates.extend(path.split(':').map(|d| Path::new(d).join("ffprobe")));
    }
    candidates.into_iter().find(|p| p.is_file())
}

/// What is known about many files without touching unplugged disks (T23): files that exist are probed
/// (cached ones come back at once); for the rest, the last cached answer for that path, if any.
pub fn known(paths: &[PathBuf]) -> Vec<Option<MediaInfo>> {
    let here: Vec<usize> = (0..paths.len()).filter(|&i| paths[i].exists()).collect();
    let probed = probe_many(&here.iter().map(|&i| paths[i].clone()).collect::<Vec<_>>());
    let mut out: Vec<Option<MediaInfo>> = vec![None; paths.len()];
    for (k, info) in here.into_iter().zip(probed) {
        if info.error.is_none() {
            out[k] = Some(info);
        }
    }
    let c = cache().lock().unwrap();
    for (i, p) in paths.iter().enumerate() {
        if out[i].is_none() && !p.exists() {
            out[i] = c.map.get(&*p.to_string_lossy()).map(|e| e.info.clone());
        }
    }
    out
}

/// Probes many files in parallel. Cached results come back without running ffprobe.
pub fn probe_many(paths: &[PathBuf]) -> Vec<MediaInfo> {
    let mut out: Vec<Option<MediaInfo>> = vec![None; paths.len()];
    let mut todo = Vec::new();
    {
        let c = cache().lock().unwrap();
        for (i, p) in paths.iter().enumerate() {
            let key = p.to_string_lossy().into_owned();
            match (c.map.get(&key), stamp(p)) {
                (Some(e), Some((s, m))) if e.size == s && e.mtime == m => out[i] = Some(e.info.clone()),
                _ => todo.push(i),
            }
        }
    }
    if !todo.is_empty() {
        let probe = ffprobe_path();
        let workers = thread::available_parallelism().map(|n| n.get()).unwrap_or(4).min(8);
        let chunks: Vec<Vec<usize>> = todo.chunks(todo.len().div_ceil(workers)).map(|c| c.to_vec()).collect();
        let results: Vec<(usize, MediaInfo)> = thread::scope(|s| {
            let handles: Vec<_> = chunks
                .into_iter()
                .map(|chunk| {
                    let probe = probe.clone();
                    s.spawn(move || {
                        chunk.into_iter().map(|i| (i, probe_one(probe.as_deref(), &paths[i]))).collect::<Vec<_>>()
                    })
                })
                .collect();
            handles.into_iter().flat_map(|h| h.join().unwrap_or_default()).collect()
        });
        let mut c = cache().lock().unwrap();
        for (i, info) in results {
            // Do not cache "ffprobe missing": it may be installed later.
            if let (true, Some((size, mtime))) = (probe.is_some(), stamp(&paths[i])) {
                c.map.insert(info.path.clone(), CacheEntry { size, mtime, info: info.clone() });
                c.dirty = true;
            }
            out[i] = Some(info);
        }
        drop(c);
        save_cache();
    }
    out.into_iter().flatten().collect()
}

fn probe_one(ffprobe: Option<&Path>, path: &Path) -> MediaInfo {
    let mut info = MediaInfo { path: path.to_string_lossy().into_owned(), ..Default::default() };
    let Some(ffprobe) = ffprobe else {
        info.error = Some("ffprobe не знайдено — постав «Відео й звук» в Налаштуваннях (⌘,) → Додатково".into());
        return info;
    };
    match run_ffprobe(ffprobe, path) {
        Ok(v) => fill(&mut info, &v),
        Err(e) => info.error = Some(e),
    }
    info
}

fn run_ffprobe(ffprobe: &Path, path: &Path) -> Result<Value, String> {
    let mut child = Command::new(ffprobe)
        .args(["-v", "error", "-print_format", "json", "-show_format", "-show_streams"])
        .arg(path)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| e.to_string())?;
    let deadline = Instant::now() + Duration::from_secs(10);
    // Read stdout on a thread so a chatty ffprobe cannot block on a full pipe.
    let mut stdout = child.stdout.take().ok_or("немає stdout")?;
    let reader = thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = std::io::Read::read_to_end(&mut stdout, &mut buf);
        buf
    });
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let buf = reader.join().unwrap_or_default();
                if !status.success() {
                    return Err("не вдалося прочитати файл".into());
                }
                return serde_json::from_slice(&buf).map_err(|e| e.to_string());
            }
            Ok(None) if Instant::now() > deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("ffprobe не відповів за 10 с".into());
            }
            Ok(None) => thread::sleep(Duration::from_millis(5)),
            Err(e) => return Err(e.to_string()),
        }
    }
}

fn num(v: &Value) -> f64 {
    match v {
        Value::Number(n) => n.as_f64().unwrap_or(0.0),
        Value::String(s) => s.parse().unwrap_or(0.0),
        _ => 0.0,
    }
}

fn rate(s: &str) -> f64 {
    let mut it = s.split('/');
    let (a, b) = (it.next().and_then(|x| x.parse::<f64>().ok()), it.next().and_then(|x| x.parse::<f64>().ok()));
    match (a, b) {
        (Some(a), Some(b)) if b > 0.0 => a / b,
        (Some(a), None) => a,
        _ => 0.0,
    }
}

const IMAGE_CODECS: &[&str] = &["mjpeg", "png", "tiff", "bmp", "webp", "hevc_image", "jpegxl", "gif", "dpx", "exr"];

fn fill(info: &mut MediaInfo, v: &Value) {
    let streams = v["streams"].as_array().cloned().unwrap_or_default();
    let format = &v["format"];
    let video = streams.iter().find(|s| s["codec_type"] == "video" && s["disposition"]["attached_pic"] != 1);
    let audio = streams.iter().find(|s| s["codec_type"] == "audio");
    info.duration = num(&format["duration"]);
    info.bitrate = num(&format["bit_rate"]) as u64;
    let fmt_name = format["format_name"].as_str().unwrap_or("");
    if let Some(s) = video {
        let codec = s["codec_name"].as_str().unwrap_or("");
        let still = fmt_name.contains("image2")
            || fmt_name.ends_with("_pipe")
            || (IMAGE_CODECS.contains(&codec) && info.duration < 0.05);
        info.kind = if still { "image" } else { "video" }.into();
        let (mut w, mut h) = (num(&s["width"]) as u32, num(&s["height"]) as u32);
        if rotation(s).rem_euclid(180) == 90 {
            std::mem::swap(&mut w, &mut h);
        }
        info.width = w;
        info.height = h;
        if !still {
            let avg = rate(s["avg_frame_rate"].as_str().unwrap_or(""));
            let real = rate(s["r_frame_rate"].as_str().unwrap_or(""));
            info.fps = if avg > 0.0 { avg } else { real };
            // Phones record variable frame rate: the nominal rate is far off the average.
            info.vfr = real > 0.0 && avg > 0.0 && ((real - avg).abs() / avg > 0.05 || real > 240.0);
            info.codec = codec_name(codec, s["profile"].as_str().unwrap_or(""));
            let pix = s["pix_fmt"].as_str().unwrap_or("");
            info.bit_depth = if pix.contains("12") { 12 } else if pix.contains("10") { 10 } else if pix.is_empty() { 0 } else { 8 };
            info.hdr = match s["color_transfer"].as_str().unwrap_or("") {
                "arib-std-b67" => "HLG".into(),
                "smpte2084" => "PQ".into(),
                _ => String::new(),
            };
        } else {
            info.codec = codec.to_uppercase().replace("MJPEG", "JPEG");
        }
    } else if audio.is_some() {
        info.kind = "audio".into();
    }
    if let Some(a) = audio {
        let ch = num(&a["channels"]) as u32;
        info.audio = match ch {
            0 => String::new(),
            1 => "моно".into(),
            2 => "стерео".into(),
            n => format!("{n} кан."),
        };
        if info.kind == "audio" {
            info.codec = codec_name(a["codec_name"].as_str().unwrap_or(""), "");
        }
    }
}

fn rotation(s: &Value) -> i64 {
    if let Some(r) = s["tags"]["rotate"].as_str().and_then(|r| r.parse::<i64>().ok()) {
        return r;
    }
    s["side_data_list"]
        .as_array()
        .and_then(|l| l.iter().find_map(|d| d.get("rotation").map(|r| num(r) as i64)))
        .unwrap_or(0)
}

fn codec_name(codec: &str, profile: &str) -> String {
    match codec {
        "h264" => "H.264".into(),
        "hevc" => "HEVC".into(),
        "prores" => {
            if profile.is_empty() { "ProRes".into() } else { format!("ProRes {profile}") }
        }
        "av1" => "AV1".into(),
        "vp9" => "VP9".into(),
        "dnxhd" => "DNxHD".into(),
        "mpeg2video" => "MPEG-2".into(),
        "mpeg4" => "MPEG-4".into(),
        "aac" => "AAC".into(),
        "mp3" => "MP3".into(),
        "flac" => "FLAC".into(),
        "alac" => "ALAC".into(),
        "opus" => "Opus".into(),
        c if c.starts_with("pcm_") => "PCM".into(),
        c => c.to_uppercase(),
    }
}

use rlcore::media;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

fn tmp(tag: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("rlmedia-{}-{}", tag, std::process::id()));
    let _ = fs::remove_dir_all(&p);
    fs::create_dir_all(&p).unwrap();
    p
}

fn ffmpeg() -> PathBuf {
    let p = media::ffprobe_path().expect("ffprobe потрібен для тестів").with_file_name("ffmpeg");
    assert!(p.is_file(), "ffmpeg потрібен для тестів");
    p
}

fn make_clip(out: &Path, extra: &[&str]) {
    let st = Command::new(ffmpeg())
        .args(["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=640x360:rate=25:duration=2",
               "-f", "lavfi", "-i", "sine=frequency=440:duration=2", "-ac", "2", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest"])
        .args(extra)
        .arg(out)
        .status()
        .unwrap();
    assert!(st.success());
}

#[test]
fn probes_clip_rotation_nfd_cache_and_broken() {
    let d = tmp("probe");
    media::use_cache_file(&d.join("cache.json"));
    let clip = d.join("Мии\u{0306}_кліп.mp4"); // NFD "й"
    make_clip(&clip, &[]);
    let rotated = d.join("vertical.mov");
    let st = Command::new(ffmpeg())
        .args(["-v", "error", "-y", "-display_rotation", "90", "-i"])
        .arg(&clip)
        .args(["-c", "copy"])
        .arg(&rotated)
        .status()
        .unwrap();
    assert!(st.success());
    let broken = d.join("broken.mov");
    fs::write(&broken, b"not a video at all").unwrap();

    let r = media::probe_many(&[clip.clone(), rotated.clone(), broken.clone()]);
    assert_eq!(r.len(), 3);
    let c = &r[0];
    assert_eq!(c.kind, "video", "{c:?}");
    assert!((c.duration - 2.0).abs() < 0.15, "duration {}", c.duration);
    assert_eq!((c.width, c.height), (640, 360));
    assert!((c.fps - 25.0).abs() < 0.01 && !c.vfr, "fps {} vfr {}", c.fps, c.vfr);
    assert_eq!(c.codec, "H.264");
    assert_eq!(c.audio, "стерео");
    assert_eq!(c.bit_depth, 8);
    assert_eq!((r[1].width, r[1].height), (360, 640), "rotation {:?}", r[1]);
    assert!(r[2].error.is_some(), "broken file reports an error");

    // Second call is served from the cache: identical, even with ffprobe unreachable for this file.
    let again = media::probe_many(std::slice::from_ref(&clip));
    assert_eq!(again[0], r[0]);
    assert!(d.join("cache.json").exists());
}

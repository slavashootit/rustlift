//! T31: speed change. A test tone in every format: length, pitch in both modes, same format, original untouched.

use rlcore::convert::{self, Opts};
use rlcore::ops;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

fn ff(args: &[&str]) -> Vec<u8> {
    let o = Command::new(convert::tool("ffmpeg").unwrap()).args(["-v", "error"]).args(args).output().unwrap();
    assert!(o.status.success(), "{args:?}: {}", String::from_utf8_lossy(&o.stderr));
    o.stdout
}

/// (seconds, tone in Hz) of a mono decode, by counting upward zero crossings in the middle.
fn measure(f: &Path) -> (f64, f64) {
    let raw = ff(&["-i", f.to_str().unwrap(), "-ac", "1", "-ar", "48000", "-f", "f32le", "-"]);
    let x: Vec<f32> = raw.as_chunks::<4>().0.iter().map(|c| f32::from_le_bytes(*c)).collect();
    let mid = &x[x.len() / 10..x.len() * 9 / 10];
    let up = mid.windows(2).filter(|w| w[0] <= 0.0 && w[1] > 0.0).count();
    (x.len() as f64 / 48000.0, up as f64 * 48000.0 / mid.len() as f64)
}

fn run(src: &Path, speed: f64, shift_pitch: bool) -> PathBuf {
    let before = fs::read(src).unwrap();
    let id = convert::start(vec![src.into()], Opts { target: "speed".into(), speed, shift_pitch, ..Default::default() }).unwrap();
    let s = loop {
        let s = ops::get_job(id).unwrap().status();
        if matches!(s.state, "done" | "failed" | "cancelled") {
            break s;
        }
        std::thread::sleep(Duration::from_millis(30));
    };
    assert_eq!(s.state, "done", "{}: {:?}", src.display(), s.error);
    assert_eq!(fs::read(src).unwrap(), before, "оригінал змінився");
    PathBuf::from(&s.pairs[0].1)
}

#[test]
fn speed_keeps_format_and_follows_the_mode() {
    let d = std::env::temp_dir().join(format!("rl-speed-{}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    for ext in ["wav", "mp3", "m4a", "flac", "aiff", "ogg", "opus"] {
        let src = d.join(format!("тон.{ext}"));
        ff(&["-f", "lavfi", "-i", "sine=frequency=440:duration=8:sample_rate=48000", "-ac", "2", "-strict", "-2", src.to_str().unwrap()]);
        for (k, shift) in [(1.25, false), (1.25, true), (0.25, false), (4.0, false), (0.75, true)] {
            let dest = run(&src, k, shift);
            assert_eq!(dest.extension().unwrap(), ext);
            let (len, hz) = measure(&dest);
            let want = if shift { 440.0 * k } else { 440.0 };
            assert!((len - 8.0 / k).abs() < 0.3, "{ext} {k} {shift}: тривалість {len}");
            assert!((hz - want).abs() < want * 0.02, "{ext} {k} {shift}: тон {hz}, треба {want}");
            fs::remove_file(dest).unwrap();
        }
    }
    let named = run(&d.join("тон.wav"), 1.25, false);
    assert_eq!(named.file_name().unwrap(), "тон (1,25×).wav");
    assert_eq!(run(&d.join("тон.wav"), 1.25, false).file_name().unwrap(), "тон (1,25×) (2).wav");
    assert!(fs::read_dir(&d).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().starts_with(".rlconv-")));
    for bad in [1.0, 0.1, 5.0, 0.0] {
        assert!(convert::start(vec![d.join("тон.wav")], Opts { target: "speed".into(), speed: bad, ..Default::default() }).is_err(), "{bad}");
    }
    let _ = fs::remove_dir_all(&d);
}

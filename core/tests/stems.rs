//! T32: the four sound functions on a real run of the local models (skipped when the engine is not installed).

use rlcore::convert::{self, Opts};
use rlcore::ops;
use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::time::Duration;

fn sh(prog: &str, args: &[&str]) -> String {
    let o = Command::new(convert::tool(prog).unwrap()).args(args).output().unwrap();
    assert!(o.status.success(), "{prog} {args:?}: {}", String::from_utf8_lossy(&o.stderr));
    String::from_utf8_lossy(&o.stdout).into_owned()
}

fn duration(f: &str) -> f64 {
    sh("ffprobe", &["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", f]).trim().parse().unwrap()
}

#[test]
fn four_functions_write_new_files_and_keep_the_original() {
    if convert::stems_python("sep").is_none() || convert::stems_python("cv").is_none() {
        return eprintln!("SKIP: рушій доріжок не встановлено");
    }
    let d = std::env::temp_dir().join(format!("rl-stems-{}", std::process::id()));
    let _ = fs::remove_dir_all(&d);
    fs::create_dir_all(&d).unwrap();
    // a spoken voice over hiss, mono MP3: the separation path has to make it stereo itself
    let voice = d.join("v.aiff");
    sh("say", &["-o", voice.to_str().unwrap(), "one two three four five six seven eight nine ten"]);
    let src = d.join("трек.mp3");
    sh("ffmpeg", &["-v", "error", "-y", "-i", voice.to_str().unwrap(), "-f", "lavfi", "-i", "anoisesrc=amplitude=0.03", "-filter_complex", "amix=inputs=2:duration=first:normalize=0", "-ac", "1", src.to_str().unwrap()]);
    fs::remove_file(voice).unwrap();
    let before = fs::read(&src).unwrap();
    let len = duration(src.to_str().unwrap());
    for (target, names) in [("stem_voice", vec!["голос"]), ("stem_minus", vec!["мінус"]), ("stem_drums", vec!["барабани", "без барабанів"]), ("denoise", vec!["без шуму"])] {
        let id = convert::start(vec![src.clone()], Opts { target: target.into(), strength: 80, ..Default::default() }).unwrap();
        let s = loop {
            let s = ops::get_job(id).unwrap().status();
            if matches!(s.state, "done" | "failed" | "cancelled") {
                break s;
            }
            std::thread::sleep(Duration::from_millis(200));
        };
        assert_eq!(s.state, "done", "{target}: {:?}", s.error);
        let mut made: Vec<PathBuf> = s.pairs.iter().map(|p| PathBuf::from(&p.1)).collect();
        made.sort();
        let mut want: Vec<PathBuf> = names.iter().map(|n| d.join(format!("трек ({n}).wav"))).collect();
        want.sort();
        assert_eq!(made, want, "{target}: усі нові файли в списку (їх прибирає ⌘Z)");
        for f in made {
            assert!((duration(f.to_str().unwrap()) - len).abs() < 0.2, "{target}: тривалість");
        }
    }
    assert_eq!(fs::read(&src).unwrap(), before, "оригінал змінився");
    assert!(fs::read_dir(&d).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().starts_with(".rlconv-")));
    let _ = fs::remove_dir_all(&d);
}

//! Manual conversion from the terminal (same core path as the window):
//! `cargo run --release --example convert -- jpg [quality=90] [side=0] [mb=50] [proxy=h264] файл…`
//! T25: `light height=720`, `shrink mb=25 from=1:20 to=2:00`, `audio_copy`, `text`, `pdf name=… page=a4`,
//! `pdf_shrink level=strong`, `speed speed=1.25 [pitch=shift]`, `pdf_pages pages=1-3,7 mode=keep|drop|rotate`.
//! Prints the menu for the files, then progress and the result. Originals are only read.

use rlcore::{convert, ops};
use std::path::PathBuf;
use std::time::Duration;

fn main() {
    let mut args = std::env::args().skip(1);
    let mut o = convert::Opts { target: args.next().unwrap_or_default(), ..Default::default() };
    let mut files = Vec::new();
    for a in args {
        match a.split_once('=') {
            Some(("quality", v)) => o.quality = v.parse().unwrap_or(90),
            Some(("side", v)) => o.max_side = v.parse().unwrap_or(0),
            Some(("mb", v)) => o.mb = v.parse().unwrap_or(0),
            Some(("dpi", v)) => o.dpi = v.parse().unwrap_or(0),
            Some(("proxy", v)) => o.proxy = v.into(),
            Some(("height", v)) => o.height = v.parse().unwrap_or(1080),
            Some(("from", v)) => o.from = convert::parse_clock(v).unwrap_or(0.0),
            Some(("to", v)) => o.to = convert::parse_clock(v).unwrap_or(0.0),
            Some(("level", v)) => o.pdf_level = v.into(),
            Some(("page", v)) => o.page = v.into(),
            Some(("pages", v)) => o.pages = v.into(),
            Some(("mode", v)) => o.pages_mode = v.into(),
            Some(("name", v)) => o.name = v.into(),
            Some(("strength", v)) => o.strength = v.parse().unwrap_or(0),
            Some(("speed", v)) => o.speed = v.parse().unwrap_or(0.0),
            Some(("pitch", v)) => o.shift_pitch = v == "shift",
            _ => files.push(PathBuf::from(a)),
        }
    }
    for t in convert::targets(&files) {
        println!("меню: {} ({} з {})", t.title, t.count, files.len());
    }
    let id = match convert::start(files, o) {
        Ok(id) => id,
        Err(e) => return eprintln!("не почалось: {e}"),
    };
    loop {
        let s = ops::get_job(id).unwrap().status();
        if matches!(s.state, "done" | "failed" | "cancelled") {
            println!("{}: {} з {} файлів", s.state, s.done_files, s.total_files);
            for (a, b) in &s.pairs {
                println!("  {a} → {b}");
            }
            if let Some(e) = s.error {
                println!("  помилка: {e}");
            }
            break;
        }
        for c in &s.current {
            println!("  … {} {:.0} %", c.path.rsplit('/').next().unwrap_or(""), c.frac * 100.0);
        }
        std::thread::sleep(Duration::from_millis(500));
    }
}

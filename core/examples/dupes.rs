//! Manual duplicate check from the terminal (reads files, never changes them):
//! `cargo run --release --example dupes -- [disk name or uuid prefix | all] [min MB]`.
use rlcore::{dupes, index};
use std::sync::Arc;

fn main() {
    let home = std::path::PathBuf::from(std::env::var("HOME").unwrap()).join("Library/Application Support/Rustlift");
    index::init(&home.join("index"));
    let args: Vec<String> = std::env::args().skip(1).collect();
    let want = args.first().map(|s| s.to_lowercase()).unwrap_or_else(|| "all".into());
    let min_mb: u64 = args.get(1).and_then(|s| s.parse().ok()).unwrap_or(1);
    let cats: Vec<Arc<index::Catalog>> = index::catalogs()
        .into_iter()
        .filter(|c| want == "all" || c.uuid.to_lowercase().starts_with(&want) || c.name.to_lowercase().contains(&want))
        .collect();
    if cats.is_empty() {
        eprintln!("Немає каталогу для «{want}». Є: {}", index::catalogs().iter().map(|c| c.name.clone()).collect::<Vec<_>>().join(", "));
        std::process::exit(1);
    }
    println!("Диски: {}", cats.iter().map(|c| c.name.as_str()).collect::<Vec<_>>().join(", "));
    let mut cache = dupes::Cache::load(&home.join("dupes-cache.json"));
    let p = dupes::Progress::default();
    let done = std::sync::atomic::AtomicBool::new(false);
    let r = std::thread::scope(|s| {
        s.spawn(|| {
            use std::sync::atomic::Ordering::Relaxed;
            let mut tick = 0u32;
            while !done.load(Relaxed) {
                std::thread::sleep(std::time::Duration::from_millis(200));
                tick += 1;
                if !tick.is_multiple_of(25) {
                    continue;
                }
                eprintln!(
                    "  … {}: {} з {} файлів, {:.1} з {:.1} ГБ",
                    dupes::PHASES[p.phase.load(Relaxed).min(3)],
                    p.done_files.load(Relaxed),
                    p.total_files.load(Relaxed),
                    p.done_bytes.load(Relaxed) as f64 / 1e9,
                    p.total_bytes.load(Relaxed) as f64 / 1e9
                );
            }
        });
        let r = dupes::find(&cats, min_mb * 1_000_000, &mut cache, &p);
        done.store(true, std::sync::atomic::Ordering::Relaxed);
        r
    });
    println!(
        "{} груп · можна звільнити {:.2} ГБ (точно {:.2} ГБ) · кандидатів {} · прочитано {:.2} ГБ · з кешу {} · {:.0} мс",
        r.group_count,
        r.wasted as f64 / 1e9,
        r.sure_wasted as f64 / 1e9,
        r.candidates,
        r.hashed_bytes as f64 / 1e9,
        r.cache_hits,
        r.millis
    );
    for g in r.groups.iter().take(15) {
        let mark = if g.sure { "точно   " } else { "ймовірно" };
        println!("\n{mark} {:>8.1} МБ × {}  звільнить {:.1} МБ  [{}]  {}", g.size as f64 / 1e6, g.copies.len(), g.wasted as f64 / 1e6, g.kind, g.name);
        for (i, c) in g.copies.iter().enumerate() {
            let keep = if i == g.keep { format!("  ← лишити ({})", g.why) } else { String::new() };
            let state = if c.online { "" } else { " (у шухляді)" };
            println!("    {}{state}: {}{keep}", c.volume, c.path);
        }
    }
}
